# AWS permissions reference

IAM and RBAC permissions for deploying and running Platforma on AWS EKS. Service account namespaces: the manual path ([advanced-installation.md](advanced-installation.md)) puts the controllers in `kube-system`. The CloudFormation stack puts the Cluster Autoscaler, ALB Controller and External DNS in the Platforma namespace (default `platforma`).

---

## 1. Deployer permissions

IAM actions for the user or role that deploys the infrastructure (CloudFormation or manual).

### Ready-made policy documents

Three managed-policy JSON files cover the deployer role. They are split because one managed policy is capped at 6,144 characters.

| File | Scope |
|------|-------|
| `deployer-policy-1-infra.json` | CloudFormation, EC2/VPC networking, EKS, EFS, KMS grants for default service encryption |
| `deployer-policy-2-services.json` | ACM, Route53 (cert validation), S3 buckets, ECR, CodeBuild, Lambda, CloudWatch Logs, SSM parameters, Secrets Manager secrets of the secret parameters (`platforma/<CLUSTER_NAME>/*`) |
| `deployer-policy-3-iam.json` | IAM roles/policies/OIDC provider created by the stack, `PassRole`, service-linked roles |

Replace the placeholders before you attach them:

| Placeholder | Value |
|-------------|-------|
| `<ACCOUNT_ID>` | 12-digit AWS account ID the stack is deployed into |
| `<REGION>` | Deployment region, e.g. `eu-west-2` |
| `<CLUSTER_NAME>` | The **Cluster name** stack parameter |
| `<HOSTED_ZONE_ID>` | Route53 hosted zone ID used for ACM DNS validation |

The S3 statement covers the generated bucket (`platforma-<CLUSTER_NAME>-*`). For a pre-existing bucket in the **S3 bucket name** parameter, add its ARNs (bucket and `bucket/*`) to the `S3PlatformaBuckets` statement in `deployer-policy-2-services.json`.

Run from the directory with the policy files. It writes `filled-deployer-policy-*.json`:

```bash
ACCOUNT_ID=123456789012 REGION=eu-west-2 CLUSTER_NAME=platforma HOSTED_ZONE_ID=Z0123456789ABCDEFGHIJ
for f in deployer-policy-*.json; do
  sed -e "s/<ACCOUNT_ID>/$ACCOUNT_ID/g" -e "s/<REGION>/$REGION/g" \
      -e "s/<CLUSTER_NAME>/$CLUSTER_NAME/g" -e "s/<HOSTED_ZONE_ID>/$HOSTED_ZONE_ID/g" \
      "$f" > "filled-$f"
done
```

The tables below list the actions by service and purpose.

### EKS

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `eks:CreateCluster` | `*` | Create EKS cluster |
| `eks:DescribeCluster` | `*` | Read cluster configuration |
| `eks:DeleteCluster` | `*` | Cleanup |
| `eks:CreateNodegroup` | `*` | Create managed node groups |
| `eks:DeleteNodegroup` | `*` | Cleanup |
| `eks:DescribeNodegroup` | `*` | Read node group status |
| `eks:CreateAddon` | `*` | Install EBS/EFS CSI drivers |
| `eks:DescribeAddon` | `*` | Read addon status |
| `eks:DeleteAddon` | `*` | Cleanup |
| `eks:TagResource` | `*` | Tag cluster resources |
| `eks:ListNodegroups` | `*` | List node groups for ASG tagging |

### EC2 / VPC

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `ec2:CreateVpc` | `*` | Create VPC (if not using existing) |
| `ec2:DeleteVpc` | `*` | Cleanup |
| `ec2:CreateSubnet` | `*` | Create public and private subnets |
| `ec2:DeleteSubnet` | `*` | Cleanup |
| `ec2:CreateSecurityGroup` | `*` | Security groups for EFS, cluster |
| `ec2:DeleteSecurityGroup` | `*` | Cleanup |
| `ec2:AuthorizeSecurityGroupIngress` | `*` | Allow NFS traffic to EFS |
| `ec2:RevokeSecurityGroupIngress` | `*` | Cleanup |
| `ec2:CreateInternetGateway` | `*` | Internet access for public subnets |
| `ec2:DeleteInternetGateway` | `*` | Cleanup |
| `ec2:AttachInternetGateway` | `*` | Attach IGW to VPC |
| `ec2:DetachInternetGateway` | `*` | Cleanup |
| `ec2:CreateNatGateway` | `*` | Outbound internet for private subnets |
| `ec2:DeleteNatGateway` | `*` | Cleanup |
| `ec2:AllocateAddress` | `*` | Elastic IP for NAT gateway |
| `ec2:ReleaseAddress` | `*` | Cleanup |
| `ec2:CreateRouteTable` | `*` | Routing for public/private subnets |
| `ec2:DeleteRouteTable` | `*` | Cleanup |
| `ec2:CreateRoute` | `*` | Route rules |
| `ec2:DeleteRoute` | `*` | Cleanup |
| `ec2:AssociateRouteTable` | `*` | Bind route tables to subnets |
| `ec2:DisassociateRouteTable` | `*` | Cleanup |
| `ec2:DescribeVpcs` | `*` | Read VPC state |
| `ec2:DescribeSubnets` | `*` | Read subnet state |
| `ec2:DescribeSecurityGroups` | `*` | Read security group state |
| `ec2:DescribeAvailabilityZones` | `*` | Discover AZs in region |
| `ec2:DescribeRouteTables` | `*` | Read routing state |
| `ec2:DescribeInternetGateways` | `*` | Read IGW state |
| `ec2:DescribeNatGateways` | `*` | Read NAT state |
| `ec2:DescribeAddresses` | `*` | Read EIP state |
| `ec2:CreateTags` | `*` | Tag resources |
| `ec2:CreateLaunchTemplate` | `*` | Node group launch templates |
| `ec2:DescribeLaunchTemplateVersions` | `*` | Read launch templates |
| `ec2:RunInstances` | `*` | Launch EC2 instances for node groups |
| `ec2:DescribeNetworkInterfaces` | `*` | Read ENI state (EFS mount targets) |
| `ec2:CreateNetworkInterface` | `*` | EFS mount targets create an ENI per subnet under the caller |
| `ec2:DeleteNetworkInterface` | `*` | Cleanup of mount-target ENIs |
| `ec2:ModifyNetworkInterfaceAttribute` | `*` | Attach mount-target ENI security groups |

### Auto Scaling

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `autoscaling:CreateOrUpdateTags` | `*` | Tag ASGs for Cluster Autoscaler discovery (post-deploy step) |

### EFS

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `elasticfilesystem:CreateFileSystem` | `*` | Create workspace filesystem |
| `elasticfilesystem:DeleteFileSystem` | `*` | Cleanup |
| `elasticfilesystem:DescribeFileSystems` | `*` | Read filesystem state |
| `elasticfilesystem:CreateMountTarget` | `*` | Mount targets per subnet |
| `elasticfilesystem:DeleteMountTarget` | `*` | Cleanup |
| `elasticfilesystem:DescribeMountTargets` | `*` | Read mount target state |
| `elasticfilesystem:TagResource` | `*` | Tag filesystem |

### S3

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `s3:CreateBucket` | `*` | Create primary storage bucket |
| `s3:DeleteBucket` | `*` | Cleanup |
| `s3:PutBucketEncryption` | `*` | Enable server-side encryption |
| `s3:PutBucketPublicAccessBlock` | `*` | Block public access |
| `s3:PutBucketVersioning` | `*` | Enable versioning |
| `s3:PutBucketPolicy` | `*` | Set S3 bucket policy (HTTPS enforcement, access restriction) |
| `s3:GetBucketPolicy` | `*` | Read bucket policy state |
| `s3:DeleteBucketPolicy` | `*` | Cleanup |
| `s3:PutLifecycleConfiguration` | `*` | Set the lifecycle rules (abort incomplete uploads, Intelligent-Tiering) |
| `s3:GetLifecycleConfiguration` | `*` | Read the lifecycle rules |
| `s3:TagResource` | Bucket | Tag the bucket (CloudFormation stack tag propagation) |

### ACM / Route53 (required — TLS certificate and DNS)

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `acm:RequestCertificate` | `*` | Create ACM certificate |
| `acm:DescribeCertificate` | `*` | Read certificate status |
| `acm:DeleteCertificate` | `*` | Cleanup |
| `route53:ChangeResourceRecordSets` | Hosted zone | DNS validation records |
| `route53:GetChange` | `*` | Wait for DNS propagation |

### IAM

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `iam:CreateRole` | `*` | Cluster, node, IRSA roles |
| `iam:DeleteRole` | `*` | Cleanup |
| `iam:AttachRolePolicy` | `*` | Attach managed policies |
| `iam:DetachRolePolicy` | `*` | Cleanup |
| `iam:PutRolePolicy` | `*` | Inline policies for IRSA |
| `iam:DeleteRolePolicy` | `*` | Cleanup |
| `iam:CreatePolicy` | `*` | Custom policies (S3, autoscaler) |
| `iam:DeletePolicy` | `*` | Cleanup |
| `iam:GetRole` | `*` | Read role state |
| `iam:PassRole` | `*` | Pass roles to EKS/EC2 |
| `iam:CreateOpenIDConnectProvider` | `*` | OIDC for IRSA |
| `iam:DeleteOpenIDConnectProvider` | `*` | Cleanup |
| `iam:GetOpenIDConnectProvider` | `*` | Read OIDC state |
| `iam:GetPolicy` | `*` | Read managed policy state during updates |
| `iam:CreateServiceLinkedRole` | `*` | Service-linked roles for EKS/EFS |

### CloudFormation

CloudFormation path only.

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `cloudformation:CreateStack` | `*` | Deploy the template |
| `cloudformation:DeleteStack` | `*` | Cleanup |
| `cloudformation:UpdateStack` | `*` | Update parameters |
| `cloudformation:DescribeStacks` | `*` | Read stack status |
| `cloudformation:DescribeStackEvents` | `*` | Debug deployment issues |
| `cloudformation:GetTemplate` | `*` | Read template |

---

## 2. EKS cluster role

One AWS managed policy. The trust policy allows `eks.amazonaws.com`.

| Policy ARN | Purpose |
|-----------|---------|
| `arn:aws:iam::aws:policy/AmazonEKSClusterPolicy` | Allows EKS to manage cluster resources (ENIs, security groups, logging) |

---

## 3. Node group role

All managed node groups share one role. The trust policy allows `ec2.amazonaws.com`.

| Policy ARN | Purpose |
|-----------|---------|
| `arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy` | Node registration with the EKS API server |
| `arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy` | VPC CNI plugin — pod networking and IP allocation |
| `arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly` | Pull container images from Amazon ECR |

CSI driver policies are not on this role. The CSI drivers use their own IRSA roles (section 4).

---

## 4. CSI driver service accounts (IRSA)

The role ARN is set with `ServiceAccountRoleArn` on the EKS addon, so no service account annotation is needed.

### EBS CSI driver

Bound to Kubernetes service account `ebs-csi-controller-sa` in namespace `kube-system` via OIDC federation.

| Policy ARN | Purpose |
|-----------|---------|
| `arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy` | Provision and manage EBS volumes (gp3 for database/main storage) |

### EFS CSI driver

Bound to Kubernetes service account `efs-csi-controller-sa` in namespace `kube-system` via OIDC federation.

| Policy ARN | Purpose |
|-----------|---------|
| `arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy` | Mount EFS filesystems for shared workspace |

---

## 5. Platforma service account (IRSA)

Two roles, bound through OIDC to the service accounts `platforma` (server) and `platforma-jobs` (jobs) in the Platforma namespace.

The server role has the S3 policy below, scoped to the primary bucket (and read on the data-library buckets). The jobs role has **no policy**: the backend moves all data between the workspace, the primary bucket and the libraries, so job pods need no AWS rights. To give jobs rights anyway, list IAM managed policy ARNs in the `JobsPolicyArns` parameter.

Server role:

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `s3:ListBucket` | `arn:aws:s3:::<bucket>` | List objects in bucket |
| `s3:ListBucketMultipartUploads` | `arn:aws:s3:::<bucket>` | List in-progress multipart uploads |
| `s3:GetObject` | `arn:aws:s3:::<bucket>/*` | Read objects |
| `s3:PutObject` | `arn:aws:s3:::<bucket>/*` | Write objects |
| `s3:DeleteObject` | `arn:aws:s3:::<bucket>/*` | Delete objects |
| `s3:GetObjectAttributes` | `arn:aws:s3:::<bucket>/*` | Get object metadata |
| `s3:AbortMultipartUpload` | `arn:aws:s3:::<bucket>/*` | Clean up failed multipart uploads |
| `s3:ListMultipartUploadParts` | `arn:aws:s3:::<bucket>/*` | List parts of multipart uploads |

No wildcard bucket resources.

CloudFormation only:
- For each data library without access keys, the server role also gets `s3:ListBucket`, `s3:ListBucketMultipartUploads` on the library bucket and `s3:GetObject`, `s3:GetObjectAttributes` on its objects.
- The bucket policy denies `s3:*` without TLS (`aws:SecureTransport: false`). Access control is IAM only, so account administrators keep access after the stack and its roles are deleted.

---

## 6. Cluster Autoscaler service account (IRSA)

Service account `cluster-autoscaler`.

**Read-only (all resources):**

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `autoscaling:DescribeAutoScalingGroups` | `*` | Discover node groups and their current state |
| `autoscaling:DescribeAutoScalingInstances` | `*` | Get instance status within ASGs |
| `autoscaling:DescribeLaunchConfigurations` | `*` | Read launch configurations |
| `autoscaling:DescribeScalingActivities` | `*` | Monitor scaling operations |
| `autoscaling:DescribeTags` | `*` | Discover ASGs by autodiscovery tags |
| `ec2:DescribeImages` | `*` | AMI lookup |
| `ec2:DescribeInstanceTypes` | `*` | Instance type capabilities (CPU, memory) |
| `ec2:DescribeLaunchTemplateVersions` | `*` | Read launch templates |
| `ec2:GetInstanceTypesFromInstanceRequirements` | `*` | Instance type filtering |
| `eks:DescribeNodegroup` | `*` | Read managed node group configuration |

**Write (scoped to tagged ASGs):**

| Permission | Resource | Condition | Purpose |
|-----------|----------|-----------|---------|
| `autoscaling:SetDesiredCapacity` | `*` | `autoscaling:ResourceTag/eks:cluster-name` = `<cluster>` | Scale node groups up/down |
| `autoscaling:TerminateInstanceInAutoScalingGroup` | `*` | Same tag condition | Remove nodes during scale-down |

EKS adds the `eks:cluster-name` tag to managed node group ASGs, so no manual tagging is needed.

---

## 7. AWS Load Balancer Controller (IRSA)

Service account `aws-load-balancer-controller`. Upstream policy from [aws-load-balancer-controller v2.11.0](https://github.com/kubernetes-sigs/aws-load-balancer-controller), 15 statements:

| Category | Actions | Resource scope |
|----------|---------|---------------|
| Service-linked role | `iam:CreateServiceLinkedRole` | Condition: `elasticloadbalancing.amazonaws.com` |
| EC2 describe | VPCs, subnets, security groups, instances, tags, COIP pools | `*` (read-only) |
| ELB describe | Load balancers, listeners, target groups, trust stores, attributes | `*` (read-only) |
| ACM / WAF / Shield | `acm:ListCertificates`, `acm:DescribeCertificate`, WAFv2, Shield | `*` (read-only) |
| Security group management | Create, authorize/revoke ingress, delete, tag | Scoped to `elbv2.k8s.aws/cluster` tag |
| Load balancer lifecycle | Create, modify, delete load balancers and target groups | Scoped to `elbv2.k8s.aws/cluster` tag |
| Listener/rule management | Create/delete listeners and rules | `*` |
| Target registration | Register/deregister targets | Target group ARN |

---

## 8. External DNS service account (IRSA)

Service account `external-dns`.

| Permission | Resource | Purpose |
|-----------|----------|---------|
| `route53:ChangeResourceRecordSets` | `arn:aws:route53:::hostedzone/<zone-id>` | Create/update DNS records for Ingress resources |
| `route53:ListHostedZones` | `*` | Discover hosted zones |
| `route53:ListResourceRecordSets` | `*` | Read existing DNS records |
| `route53:ListTagsForResource` | `*` | Read hosted zone tags |

Writes are limited to the given hosted zone.

---

## 9. Kubernetes RBAC

Namespaced `Role` in the release namespace, bound to the Platforma service account:

| API group | Resources | Verbs |
|-----------|-----------|-------|
| `batch` | `jobs` | create, delete, get, list, watch, patch |
| `""` | `pods`, `pods/log`, `events` | get, list, watch |
| `kueue.x-k8s.io` | `workloads` | get, list, watch |
| `kueue.x-k8s.io` | `localqueues` | get, list |
| `workload.codeflare.dev` | `appwrappers` | create, delete, get, list, watch, patch |
| `""` | `configmaps` | get, list |
| `""` | `secrets` | get |

Cluster-scoped:

| Object | Created when | Grants |
|--------|--------------|--------|
| ClusterRole `<fullname>-<namespace>-kueue-capacity` | `kueue.instanceStats: true` (default) | get, list, watch on the two Platforma ClusterQueues (UI and batch) only, for the Platforma service account |
| ClusterRole `<fullname>-nvidia-device-plugin` | `kueue.pools.gpu.enabled`, `kueue.mode: dedicated`, `kueue.dedicated.createClusterResources` and `kueue.pools.gpu.devicePlugin.enabled` | get, patch on `nodes`, for the device plugin service account in `kube-system` (not the Platforma service account) |

The chart also creates cluster-scoped objects (StorageClasses with `environment: aws`, Kueue ClusterQueues and ResourceFlavors with `kueue.mode: dedicated` and `kueue.dedicated.createClusterResources`), so the user who runs `helm install` needs cluster-level rights.
