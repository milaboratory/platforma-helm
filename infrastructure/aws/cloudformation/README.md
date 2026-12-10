# Platforma on AWS EKS

One CloudFormation stack creates the infrastructure (VPC, EKS, EFS, S3, IAM, ACM) and installs the Kubernetes components (Kueue, AppWrapper, Cluster Autoscaler, ALB Controller, External DNS, Platforma) through CodeBuild.

Step-by-step onboarding and concepts: [Quick start on AWS](https://docs.platforma.bio/installation/kubernetes/quick-start-aws) and [Architecture](https://docs.platforma.bio/installation/architecture). This page is the parameter and operations reference.

## When to use this path

Use it for a new EKS cluster that the stack owns end to end (infra, cluster, addons, chart). The stack is re-applied end to end on upgrades.

**Do not apply this stack to an EKS cluster you already manage.** The deployer takes sole ownership of cluster-level resources. For example, it installs `metrics-server` as an EKS managed addon with `ResolveConflicts: OVERWRITE`, manages the `platforma-htpasswd` Secret, and assumes it owns its IAM roles, node groups and addons. It can silently overwrite operator-managed resources. For an existing cluster, use [Advanced installation](advanced-installation.md).

## Prerequisites

| Item | Notes |
|------|-------|
| AWS account | A new account has all required permissions. For sub-accounts, see [permissions.md](permissions.md). |
| Route53 hosted zone + registered domain | Required, unless you bring your own certificate and DNS record (see [Internal load balancer and your own DNS](#internal-load-balancer-and-your-own-dns)). The Desktop App needs TLS with a valid certificate. See [domain-guide.md](domain-guide.md). |
| S3 data libraries | External buckets with sample data. You need at least the bucket name. A bucket in another AWS account also needs an access key and secret key. |
| License key | [platforma.bio/getlicense](https://platforma.bio/getlicense) or [licensing@milaboratories.com](mailto:licensing@milaboratories.com) |
| Desktop App | [platforma.bio/downloads](https://platforma.bio/downloads) |
| vCPU quota | See [Cluster sizing](#cluster-sizing). |

### Supported regions

GPU pools adapt to the region. Each pool is one real GPU card, and its `gpu-memory-gib` label is that card's per-GPU VRAM. A region gets only the pools whose card it offers. At deploy time `GpuSubnetResolver` picks each pool's instance type (for example `gpu-24g` → `g6` or `g5`) and the subnets in AZs that offer it.

| Pools | Regions |
|-------|---------|
| 3g·6g·12g·24g·48g·96g | us-east-1, us-east-2, us-west-2, eu-central-1, eu-north-1, ap-northeast-1, ap-northeast-2, ap-south-1 |
| 3g·6g·12g·24g | ap-southeast-2, ca-central-1, eu-west-2, sa-east-1 |
| 48g·96g *(L40S, no 24g card)* | ap-northeast-3 |
| 24g | eu-west-1, eu-west-3 |
| 16g *(T4 last resort)* | ap-southeast-1, us-west-1 |

- `gpu-16g` (T4) exists only where no better GPU exists.
- Regions with no supported GPU get no pools. Set **Enable GPU** to `false` there. CPU-only workloads run in any region.
- Opt-in regions absent from the generated map get no GPU pools until the map is regenerated.

GPU node groups (all scale from zero):

| Pool | Instance | GPU | VRAM | vCPU | RAM | $/hr | Use case |
|------|----------|-----|------|------|-----|------|----------|
| gpu-3g | g6f.xlarge | partial L4 | 3 GB | 4 | 16 GB | $0.24 | Small inference, embedding lookups |
| gpu-6g | g6f.2xlarge | partial L4 | 6 GB | 8 | 32 GB | $0.49 | Small/medium inference, light ML |
| gpu-12g | g6f.4xlarge | partial L4 | 12 GB | 16 | 64 GB | $0.98 | Medium inference, smaller training jobs |
| gpu-16g | g4dn.2xlarge | 1× T4 | 16 GB | 8 | 32 GB | $0.75 | Last-resort GPU where nothing newer exists |
| gpu-24g | g6.2xlarge / g5.2xlarge | 1× L4 / A10G | 24 GB | 8 | 32 GB | $0.98 | UMAP, sequence search, standard ML |
| gpu-48g | g6e.2xlarge | 1× L40S | 48 GB | 8 | 64 GB | $2.36 | Large language models, structure prediction |
| gpu-96g | g6e.12xlarge | 4× L40S | 4× 48 GB | 48 | 384 GB | $10.59 | Multi-GPU, large model complexes |

## 1. Deploy CloudFormation stack

### Step 1. Create stack

**CloudFormation → Create Stack → With new resources (standard)**:

- **Prepare template**: Choose an existing template
- **Specify template**: Amazon S3 URL `https://platforma-cloudformation.s3.eu-central-1.amazonaws.com/cloudformation-eks-1-35.yaml`
- Leave **Deployer asset base URL** empty.

![create-stack-step-1.png](images/create-stack-step-1.png)

### Step 2. Specify stack details

Enter a **stack name** (for example `platforma-prod`). The parameter descriptions in the Console have the full detail.

### Cluster

| Parameter | Default | Description |
|-----------|---------|-------------|
| Cluster name | `platforma-cluster` | EKS cluster name |
| Platforma namespace | `platforma` | Kubernetes namespace for Platforma, the controllers and the IRSA trust policies |
| System node AZ | `a` | AZ suffix for the system and Platforma backend nodes. The database and log EBS volumes are zonal. On an existing deployment, set it to the AZ of the `platforma-database` PV. With an existing VPC, `a`, `b` and `c` pick the first, second and third of **Private subnet IDs**. With two subnets, use `a` or `b`. |

![CloudFormation parameters — cluster](images/cf-parameters-1.png)

### Networking

| Parameter | Default | Description |
|-----------|---------|-------------|
| VPC ID | *(empty = create new)* | Or an existing VPC ID |
| Private subnet IDs | `,,` | 2 or 3 private subnets, each in a different AZ, required with an existing VPC. **Do not clear the `,,` placeholder** when creating a new VPC. |
| Public subnet IDs | `,,` | 2 or 3 public subnets for the ALB, each in a different AZ, required with an existing VPC unless the load balancer is internal. Same placeholder rule. |
| VPC CIDR | `10.0.0.0/16` | CIDR for a new VPC. Ignored with an existing VPC. |

### DNS / TLS

| Parameter | Default | Description |
|-----------|---------|-------------|
| **Domain name** | | Platforma endpoint, for example `platforma.example.com`. Required. |
| Route53 hosted zone ID | *(empty)* | For example `Z0123456789ABCDEF`. Required unless you give a certificate ARN. |
| Existing ACM certificate ARN | *(empty)* | A certificate in this region that covers the domain name. Empty: the stack creates one. |
| Load balancer scheme | `internet-facing` | `internal`: the load balancer gets addresses in the private subnets. |

By default, the stack requests an ACM certificate and validates it with a DNS record in the hosted zone. External DNS then creates the record for the domain name. IP addresses and self-signed certificates do not work with the Desktop App.

#### Internal load balancer and your own DNS

Use this when Platforma must not be reachable from the internet, or when you cannot use a Route53 zone. For example, your company gives you a wildcard certificate and creates DNS records itself.

This makes only the load balancer private. It is not an installation without internet access:

- The EKS API endpoint stays public (and private). The deployer CodeBuild projects reach the cluster through the public endpoint.
- The nodes in the private subnets need outbound access to the internet for AWS APIs and container images, through a NAT gateway or VPC endpoints. A new VPC gets a NAT gateway; with an existing VPC, you provide it.

1. Set **Load balancer scheme** to `internal`. The load balancer gets addresses in the private subnets. With an existing VPC, these are the subnets in **Private subnet IDs**, and they need no extra tags. The stack needs no public subnet IDs.
2. Set **Existing ACM certificate ARN** to a certificate that covers the domain name, for example a certificate for `*.example.com` when the domain name is `platforma.example.com`.
3. Leave **Route53 hosted zone ID** empty. The stack then installs no External DNS. It creates no certificate, because you gave one in step 2.
4. After the stack is created, create a DNS record for the domain name that points to the DNS name of the load balancer. You find the load balancer in the EC2 console under **Load Balancers**: its tag `elbv2.k8s.aws/cluster` is the cluster name. `kubectl get ingress -n <Platforma namespace>` also shows its DNS name.

Users reach Platforma only from the VPC and the networks connected to it, for example over a VPN. The Desktop App uploads and downloads files directly to and from the S3 bucket, so users' computers must also reach Amazon S3 in the stack's region.

A change of **Load balancer scheme** on an existing stack replaces the load balancer, and the new one has a new DNS name. Update your DNS record after such a stack update.

![CloudFormation parameters — networking and DNS/TLS](images/cf-parameters-2.png)

### Platforma

| Parameter | Default | Description |
|-----------|---------|-------------|
| Deploy Platforma | `true` | `false` deploys only infrastructure and controllers (Kueue, AppWrapper, Cluster Autoscaler, ALB Controller, External DNS). |
| **License key** | **(required)** | Required when Deploy Platforma is `true`. |
| Platforma version | *(empty)* | Empty uses the template's built-in version and follows it on template updates. Set a semver to pin. |
| Custom container image | *(empty)* | Override the Platforma server image. Empty uses the chart default. |
| Platforma Helm chart | *(empty)* | Custom chart as `oci://...`. Empty uses `oci://ghcr.io/milaboratory/platforma-helm/platforma`. |
| Secrets revision | `1` | Keep `1` on a new stack. Raise it in a stack update to run the Platforma deployer again, for example after you change a secret parameter ([Changing a secret](#changing-a-secret)). |

![CloudFormation parameters — Platforma and authentication](images/cf-parameters-3.png)

### Authentication

Any number of login sources can run at once. A source turns on when its own parameters are filled in. There is no selector parameter.

| Parameter | Default | Description |
|-----------|---------|-------------|
| Google client ID / secret | *(empty)* | Turns on Google SSO. See [SSO (OIDC)](#sso-oidc). |
| Entra issuer / tenant ID / client ID | *(empty)* | Turns on Entra SSO. See [SSO (OIDC)](#sso-oidc). |
| Ldap server | *(empty)* | LDAP / AD URL, for example `ldaps://ldap.example.com:636`. **Setting it turns on LDAP login.** |
| Enable local users | `false` | Adds a local htpasswd source, typically a break-glass account for when the IdP or directory is down. |
| Htpasswd content | *(empty)* | htpasswd lines for the local source (`htpasswd -nB username`). Empty: the stack generates one `platforma` account and stores its password in SSM. See [Operator-managed htpasswd](#operator-managed-htpasswd-recommended-for-multi-user) for the limits. |
| Admin users | *(empty)* | Semicolon-separated full-match regexps that grant admin on every source. See [Admin logins](#admin-logins-adminusers). |
| Show user list | `true` | `false` on multitenant instances, so users of one tenant cannot list another tenant's users. |

Every install also has a built-in admin login. See [Admin credential](#admin-credential). A stack with no auth parameter has only that login. It does **not** fall back to a local account.

#### Combinations

| Goal | Parameters |
|------|------------|
| Google SSO only | `GoogleClientId`, `GoogleClientSecret` |
| Google **and** Entra | both IdPs' parameters. The login screen offers both. |
| SSO + local break-glass | `GoogleClientId`, `GoogleClientSecret`, `EnableLocalUsers=true` |
| SSO + corporate directory | `EntraClientId`, `EntraIssuer`, `LdapServer=ldaps://…` |
| LDAP + local break-glass | `LdapServer=ldaps://…`, `EnableLocalUsers=true` |
| All three | all of the above |

The stack always renders the multi-provider `auth.providers` scheme (backend ≥ 4.3.0) with fixed provider ids `google`, `entra`, `corp` (LDAP), `local` and the built-in `admin`.

> **Changing the set of login sources forces every user to sign in again.** The JWT signing key is derived from the source set, so adding or removing a source invalidates all sessions once. Plan it like a restart.

When SSO was the only source and you add another, users are matched on their email address, so they keep their existing records. The adopted record keeps its stored login: a record is never renamed. If that login is an opaque subject id, for example in a record made with the legacy single-provider SSO flags, the Desktop App keeps showing it.

LDAP has two bind modes, and they are mutually exclusive: bind DN template (`LdapBindDN`), or search user + search rules (`LdapSearchUser`, `LdapSearchPassword`, `LdapSearchRules`).

#### Deprecated: `AuthMethod`

CloudFormation cannot hide parameters, so `AuthMethod` is in the last parameter group. Leave its value unchanged on existing stacks. New stacks leave it empty.

A non-empty `AuthMethod` adds one more source after the slot sources and before the built-in admin. The same source is not added twice, so an htpasswd stack can add Google SSO without clearing `AuthMethod`.

| `AuthMethod` | Source it adds |
|--------------|----------------|
| `htpasswd` | local htpasswd (`EnableLocalUsers`) |
| `ldap` | LDAP (`LdapServer` must still be set) |
| `google` | Google SSO |
| `entra` | Entra SSO |

#### Admin logins: `AdminUsers`

- Semicolon-separated full-match regexps, for example `alice@example\.com;.*@admins\.example\.com`. Escape metacharacters in a literal login (`user\.name`).
- Applied to **every** source, because the backend checks a login only against the rules of the source that authenticated it.
- The admin role has the same access as the controller role.
- The matched login is the email for Google, the `preferred_username` claim for Entra, the authenticated directory username for LDAP, and the htpasswd username for local users.
- The built-in admin login needs no pattern. Leave `AdminUsers` empty if it is the only administrator you need.

Legacy per-source grants (`SsoAdminUsers` / `LdapAdminUsers` / `LocalAdminUsers`) are no longer parameters, but their grants stay. On the first deploy after the upgrade the deployer reads them from the running release and pins them in the `platforma-legacy-admin-grants` ConfigMap. Every later deploy re-applies them to the same provider ids, in addition to `AdminUsers`. To drop one, edit or delete that ConfigMap.

#### SSO (OIDC)

CloudFormation does not create the IdP application. Register an application for Platforma in your IdP first, with the PKCE flow.

| IdP | Turns on when set | Also required | Predefined / derived |
|-----|-------------------|---------------|----------------------|
| Google | `GoogleClientId` | `GoogleClientSecret` | issuer `https://accounts.google.com`, scopes, prompt |
| Entra | `EntraClientId`, `EntraTenantId` or `EntraIssuer` | `EntraClientId`, plus `EntraIssuer` or `EntraTenantId` | Issuer URL preferred. A tenant GUID derives `https://login.microsoftonline.com/{tenant}/v2.0`. |

- Entra uses a public/native OAuth client. No client secret is stored.
- Google needs a confidential client. `GoogleClientSecret` is stored in the `platforma-sso-client-secret` Secret. A further IdP with a secret would use `platforma-sso-client-secret-<provider-id>`.
- The `GoogleConfigRequired` and `EntraConfigRequired` rules fail stack creation when required parameters are missing.
- Discovery is read from `{issuer}/.well-known/openid-configuration` at runtime.
- Flags not exposed here (`subject-token-source`, `jwt-algorithm`, `redirect-port`) use backend defaults. To change them, use the [advanced installation](advanced-installation.md) path (`auth.sso.*` or `app.extraArgs`).

> **Switching an existing instance's auth method (for example LDAP→SSO) is a manual operation.** See the [LDAP→SSO migration runbook](../../ldap-to-sso-migration.md). This installer does not automate it, and it carries identity-remap, lockout and session-loss risks.

### Cluster sizing

1. Open the [Service Quotas console](https://console.aws.amazon.com/servicequotas/home/services/ec2/quotas/L-1216C47A) (Running On-Demand Standard instances, `L-1216C47A`) and read "Applied account-level quota value".
   ![service-quotas.png](images/service-quotas.png)
2. In **Deployment size (controls parallelism)**, pick the largest size your quota allows, or request an increase.

| Size | Recommended vCPU quota | Pre-flight minimum | Max single job | Largest batch node | Approx. parallelism (samples) | GPU nodes max (3g/6g/12g/24g/48g/96g) |
|------|------------------------|--------------------|----------------|--------------------|-------------------------------|---------------------------------------|
| `small` | ~400 | 190 | 62 vCPU / 484 GiB | `r7i.16xlarge` | ~4 large or ~16 small | 2/2/1/1/1/1 |
| `medium` | ~950 | 410 | 94 vCPU / 733 GiB | `r7i.24xlarge` | ~8 large or ~32 small | 4/3/2/2/2/1 |
| `large` | ~1900 | 756 | 94 vCPU / 733 GiB | `r7i.24xlarge` | ~16 large or ~64 small | 8/6/4/4/4/2 |
| `xlarge` | ~3400 | 1700 | 126 vCPU / 973 GiB | `r8i.32xlarge` | ~32 large or ~128 small | 16/12/8/8/8/4 |

- **Pre-flight minimum**: the Platforma deployer fails if the quota is below the Kueue batch + UI queue CPU. It skips the check (with a warning) if it cannot read the quota (`servicequotas:GetServiceQuota`).
- `medium` and above add a scale-from-zero `r7i.24xlarge` group (96 vCPU / 768 GiB). `xlarge` also adds `r8i.32xlarge` (128 vCPU / 1024 GiB). `small` gets neither.
- `medium` gets the 768 GiB tier because memory demand follows sample quality, not project size. One poor-quality sample that needs heavy error correction can need 600+ GiB. A request above the ceiling is reduced to the ceiling, and the job then dies out of memory.
- `xlarge` in ap-northeast-3 (no `r8i.32xlarge`) skips that group and caps a job at 94 vCPU / 733 GiB.
- The max single job is one node's *allocatable* memory, measured on a live node (486.94 GiB on `r7i.16xlarge`, 735.38 GiB on `r7i.24xlarge`, 975.37 GiB on `r8i.32xlarge`), as `floor(measured) − 2 GiB`. Do not raise a ceiling above its node's allocatable: such a job passes Kueue admission and then stays `Pending` forever. The chart does not check this.
- UI queue quota is fixed at 64 vCPU / 256 GiB for every size.

| Parameter | Default | Description |
|-----------|---------|-------------|
| Deployment size | `small` | Node group limits, Kueue quotas and the max single job (table above). |
| Enable GPU | `true` | Provision the GPU pools the region offers (scale from zero). `false` for regions without GPUs or to avoid GPU cost. Then blocks gating on `feats.hasGpu` use their CPU fallback, and `.gpuMemory()` requests fail with a clear error instead of hanging. |

![CloudFormation parameters — cluster sizing](images/cf-parameters-4.png)

### Storage

| Parameter | Default | Description |
|-----------|---------|-------------|
| S3 bucket name | *(auto-generated)* | Empty generates `platforma-<ClusterName>-<random>`, unique per stack, so retries never collide with retained buckets. The bucket is retained on stack deletion. |
| Move results to S3 Intelligent-Tiering | `true` | Objects not read for 30 days cost less, and less again after 90 days. A read brings an object back at once, with no retrieval fee. Only the instant tiers are used, so Platforma reads every object as before. S3 charges about $0.01 per 1,000 objects moved, once, and about $0.0025 per 1,000 objects a month for monitoring; objects under 128 KB stay in S3 Standard. Incomplete multipart uploads are aborted after 7 days either way. The stack owns the lifecycle rules of the bucket: an update replaces rules set by hand. |

![CloudFormation parameters — storage and data libraries](images/cf-parameters-5.png)

### Data libraries

Up to 3 external S3 buckets with sample data.

| Parameter | Description |
|-----------|-------------|
| Enable demo library | Default `true`. Adds the read-only demo data library. |
| Library name | Display name in the Desktop App. Default `library-<N>`. |
| Library bucket | S3 bucket name. The library is skipped when empty. |
| Library region | Required if the bucket is in another region than the cluster |
| Access key / Secret key | Both empty: the stack grants the Platforma IRSA roles read-only access to the bucket. Otherwise set both. |

### Step 3. Create the stack

Check "I acknowledge that..." and press **Next**.

### Step 4. Review and create

Re-check: stack name, auth parameters (Google / Entra, `LdapServer`, `EnableLocalUsers`), `DataLibrary[N]*`, `DomainName` and `HostedZoneId`, and that `LicenseKey` is not empty. Press **Submit**.

The stack takes **~20 minutes**:

1. Creates the EKS cluster, node groups, VPC (if needed), EFS, S3 bucket and IAM roles.
2. CodeBuild installs Kueue, AppWrapper, Cluster Autoscaler, ALB Controller and External DNS.
3. If `DeployPlatforma=true`: installs Platforma with the namespace, license secret and auth secrets.

Secret parameters (`LicenseKey`, `HtpasswdContent`, `LdapSearchPassword`, `GoogleClientSecret`, `DataLibrary[N]AccessKey` / `SecretKey`) are `NoEcho`: the console and the API show `****`. Each one that has a value, except the access key IDs, is kept in a Secrets Manager secret `platforma/<ClusterName>/<stack-id>/<name>`, and the deployer reads it from there, so the CodeBuild console shows only the secret ARN. The deploy trigger (a custom resource) gets only the secret ARNs and `SecretsRevision`, never the values. The stack deletes these secrets when it is deleted (with the Secrets Manager recovery window).

## 2. After installation

**Outputs** tab:

| Output | Description |
|--------|-------------|
| `PlatformaUrl` | URL for the Desktop App |
| `AdminUsername` | Username of the built-in admin login (`platforma`). Every install. |
| `AdminPasswordSSMPath` / `AdminPasswordSSMConsole` | SSM path / Console link for the admin password. Every install. |
| `DefaultUsername` | Username of the auto-generated local account (`platforma`). Only with local users enabled. |
| `UsersPasswordSSMPath` / `UsersPasswordSSMConsole` | SSM path / Console link for that password. Only with local users enabled and `HtpasswdContent` empty. |
| `S3BucketOutput` | S3 bucket. Retained on stack deletion, note it for cleanup. |
| `ClusterName` | EKS cluster name. `aws eks update-kubeconfig --name <ClusterName> --region <Region>` |
| `Region` | AWS region |
| `HelmDeployerBuildProject` | CodeBuild logs for the infra controllers |
| `PlatformaDeployerBuildProject` | CodeBuild logs for the Platforma deployment |

![CloudFormation outputs](images/cf-outputs.png)

### Retrieve the password

With local users enabled and `HtpasswdContent` empty, the stack generates the password once (SSM `/<ClusterName>/platforma/users-password`) and reuses it on later deploys. Open `UsersPasswordSSMConsole` and click **Show**. The username is `DefaultUsername` (`platforma`).

### Admin credential

Every install has a built-in admin login (provider id `admin`), whatever other sources are configured. No parameter creates or disables it. The deployer generates its password once, keeps it in SSM, and applies it as the `platforma-admin-htpasswd` Secret.

```bash
aws ssm get-parameter --name /<ClusterName>/platforma/admin-password \
  --with-decryption --query Parameter.Value --output text
```

Or use `AdminPasswordSSMConsole`. The username is the `AdminUsername` output (`platforma`).

## 3. Connect from Desktop App

1. In the Desktop App, add a new connection.
2. Enter `PlatformaUrl` (for example `https://platforma.example.com`).
3. Log in with the admin credential or another configured source.

![Platforma Desktop App — connect to remote server](images/desktop-app.png)

ALB provisioning and DNS propagation take 1-3 minutes after the stack completes. If the connection fails at first, wait and retry.

To check GPU routing, add the **GPU Detection** block and run it with default settings. The first run can take 10-15 minutes, because GPU nodes start slower than regular nodes.

## Updating Platforma

1. **CloudFormation → Stacks → your stack → Update → Replace current template**.
2. Paste the new template S3 URL.
3. Leave `PlatformaVersion` empty to use the new template's built-in version, or set a version to pin it.

Only the Platforma deployer CodeBuild project runs. Infrastructure stays unchanged. Generated passwords persist: the deployer reads them from SSM on each deploy. Backups and update policy: [Backups and updates](https://docs.platforma.bio/installation/kubernetes/backups-and-updates).

### Changing a secret

The deploy trigger does not get the values of the secret parameters (`LicenseKey`, `HtpasswdContent`, `LdapSearchPassword`, `GoogleClientSecret`, `DataLibrary[N]AccessKey` / `SecretKey`). A changed value alone updates the Secrets Manager secret, but does not run the deployer again. To apply a new value:

1. **CloudFormation → Stacks → your stack → Update → Use current template**.
2. Enter the new value of the secret parameter.
3. Set `SecretsRevision` to a larger number (for example, `1` → `2`).

The deployer runs again and reads the new value from Secrets Manager. You do not have to raise `SecretsRevision` when you set a secret parameter that was empty, or clear one that had a value: the trigger sees that the secret was added or removed.

## Operator-managed htpasswd (recommended for multi-user)

`HtpasswdContent` has a 4096-character limit (~45 users). Its value is kept in a Secrets Manager secret, and the deployer CodeBuild project shows only the secret ARN. Stacks created or updated with an older template kept the value in **plain text** in the CodeBuild environment variables: those projects and their old builds still show it (visible with `codebuild:BatchGetProjects` / `BatchGetBuilds`). For production multi-user setups, leave it empty and manage the `platforma-htpasswd` Secret with `kubectl`. The deployer does not overwrite a Secret that lacks its `platforma.bio/managed-by=deployer` annotation.

### Set up

```bash
# -c creates the file (first user only), -B = bcrypt
htpasswd -cB ~/htpasswd alice
htpasswd -B  ~/htpasswd bob

kubectl -n platforma create secret generic platforma-htpasswd \
  --from-file=htpasswd=$HOME/htpasswd \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n platforma rollout restart deployment -l app.kubernetes.io/name=platforma
```

### Add / remove users later

```bash
htpasswd -B ~/htpasswd dave              # add
htpasswd -D ~/htpasswd bob               # remove

kubectl -n platforma create secret generic platforma-htpasswd \
  --from-file=htpasswd=$HOME/htpasswd \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n platforma rollout restart deployment -l app.kubernetes.io/name=platforma
```

### Reset to auto-generated mode

```bash
kubectl -n platforma delete secret platforma-htpasswd
```

Then run the deployer again: raise `SecretsRevision` in a stack update (a stack update with no changes does not run it). The next run generates the Secret and stamps its `platforma.bio/managed-by=deployer` annotation.

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| Stack in `CREATE_IN_PROGRESS` for 20+ minutes | Usually ACM validation. In **Certificate Manager**, a certificate still `PENDING_VALIDATION` after 5+ minutes means the hosted zone ID is wrong or the domain's NS records do not point to that Route53 zone. |
| CodeBuild deployment failed | Read the logs (`HelmDeployerBuildProject`, `PlatformaDeployerBuildProject`). Common causes below. |
| `LicenseKey is required` | `LicenseKey` is required when `DeployPlatforma=true`. |
| Helm chart version not found | `PlatformaVersion` must match a published chart version. |
| `vCPU quota (...) < needed (...)` | Request an increase in the [Service Quotas console](https://console.aws.amazon.com/servicequotas/home/services/ec2/quotas/L-1216C47A), or choose a smaller deployment size. |

## Cleanup

**CloudFormation → Stacks → your stack → Delete**. The stack uninstalls the Helm releases, waits for the ALB to be removed, and cleans up DNS records before it deletes the infrastructure.

**S3, EFS and the database and logs EBS volumes are retained** to protect data. The volumes use the `gp3-retain` StorageClass (reclaim policy `Retain`); on stacks created before it, the deployer sets `Retain` on their PVs. So they stay also when the PVCs or the namespace are deleted first. Delete them by hand when no longer needed:

1. **S3**: empty and delete the bucket from `S3BucketOutput`.
2. **EFS**: delete the filesystem tagged with the cluster name.
3. **EBS**: the helm-deployer CodeBuild log of the stack deletion shows `KEPT EBS volume (database|logs): vol-...`. Delete them with `aws ec2 delete-volume --volume-id vol-...`. The EBS CSI driver tags them with `kubernetes.io/created-for/pvc/name` = `platforma-database` / `platforma-logs`.
4. **SSM master secret** `/<ClusterName>/platforma/master-secret`: it decrypts the secrets in the kept database, so the stack deletion keeps it. A new stack with the same `ClusterName` uses it again. Delete it with `aws ssm delete-parameter --name /<ClusterName>/platforma/master-secret` only together with the database volume.
