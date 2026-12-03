# Advanced installation (manual CLI)

Manual EKS setup with `eksctl`, the AWS CLI and Helm. Use it for full control over every resource, custom VPC requirements, or controllers you manage yourself. It is also the reference for adding Platforma to an existing cluster: skip the steps for what your cluster already has. Concepts and the existing-cluster checklist: [Existing cluster](https://docs.platforma.bio/installation/kubernetes/existing-cluster). One-stack setup: [CloudFormation guide](README.md).

## Prerequisites

| Tool / item | Version / notes |
|-------------|-----------------|
| AWS CLI | Deployer permissions, see [permissions.md](permissions.md) |
| eksctl | A release that supports EKS 1.35 |
| kubectl | Within one minor version of the cluster (EKS 1.35). The chart needs Kubernetes ≥ 1.31. |
| Helm | v3.12+ |
| Python 3 | Step 7 (ACM validation record parsing) |
| Route53 hosted zone | With a registered domain, see [domain-guide.md](domain-guide.md) |

### AWS On-Demand vCPU quota

The default quota of a new account is 32 vCPU. The node group maxima in `eksctl-cluster.yaml` add up to ~400 On-Demand Standard vCPU (m7i/r7i). Request an increase before you deploy. Approval usually takes minutes to a few hours.

```bash
aws service-quotas get-service-quota \
  --service-code ec2 \
  --quota-code L-1216C47A \
  --region $AWS_REGION \
  --query 'Quota.Value' --output text
```

Increase: [Service Quotas console → EC2 → Running On-Demand Standard instances](https://console.aws.amazon.com/servicequotas/home/services/ec2/quotas/L-1216C47A).

| Workload | vCPU needed | Approx. concurrent jobs |
|----------|-------------|-------------------------|
| Small team / testing | 200 | 4 large or 16 small |
| Mid-sized group | 400 | 8 large or 32 small |
| Large group | 800 | 16 large or 64 small |

## Configuration

Every step uses these variables.

```bash
# --- Required ---
export CLUSTER_NAME="platforma-cluster"
export AWS_REGION="eu-central-1"
export DOMAIN_NAME="platforma.example.com"     # TLS/gRPC endpoint
export HOSTED_ZONE_ID="Z0123456789ABCDEF"      # Route53 hosted zone ID
export MI_LICENSE="your-license-key"

# --- Optional ---
export PLATFORMA_NAMESPACE="platforma"
export PLATFORMA_VERSION="5.0.0"               # chart version
export S3_BUCKET="platforma-${CLUSTER_NAME}-$(openssl rand -hex 4)"
echo "S3 bucket: $S3_BUCKET  ← save this; the random suffix is unique per run"

# --- Derived ---
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

## Files reference

| File | Description |
|------|-------------|
| `eksctl-cluster.yaml` | EKS cluster (8 node groups, CSI driver addons). Defaults: `platforma-cluster` / `eu-central-1`. |
| `kueue-values.yaml` | Kueue Helm values with AppWrapper and ProvisioningRequest admission enabled |
| `values-aws-s3.yaml` | Platforma Helm values: `environment: aws`, EFS workspace, S3 primary storage, Kueue sized like the CloudFormation `small` size |

---

## Step 1: Create EKS cluster

```bash
sed "s/platforma-cluster/${CLUSTER_NAME}/g; s/eu-central-1/${AWS_REGION}/g" \
  eksctl-cluster.yaml | eksctl create cluster -f -
```

Takes ~15 minutes. It creates EKS 1.35 with OIDC, the addons `vpc-cni`, `coredns`, `kube-proxy`, `aws-ebs-csi-driver` and `aws-efs-csi-driver`, and these managed node groups:

| Node group | Instance | Size | Label `node.kubernetes.io/pool` | Taint |
|------------|----------|------|---------------------------------|-------|
| system | m7i.2xlarge (8 vCPU / 32 GiB) | 1-3 | `system` | none |
| platforma | m7i.4xlarge (16 vCPU / 64 GiB) | 1, pinned to AZ `<region>a` | `platforma` | `dedicated=platforma:NoSchedule` |
| ui | t3.xlarge (4 vCPU / 16 GiB) | 0-4 | `ui` | `dedicated=ui:NoSchedule` |
| batch-16c-64g | m7i.4xlarge | 0-4 | `batch` | `dedicated=batch:NoSchedule` |
| batch-32c-128g | m7i.8xlarge | 0-2 | `batch` | `dedicated=batch:NoSchedule` |
| batch-64c-256g | m7i.16xlarge | 0-1 | `batch` | `dedicated=batch:NoSchedule` |
| batch-32c-256g | r7i.8xlarge | 0-2 | `batch` | `dedicated=batch:NoSchedule` |
| batch-64c-512g | r7i.16xlarge | 0-1 | `batch` | `dedicated=batch:NoSchedule` |

- The Platforma server runs only on the `platforma` node (`values-aws-s3.yaml` sets the node selector and toleration). Its database and log EBS volumes are zonal, so the node is pinned to one AZ. Change the AZ in the file if your volumes live elsewhere.
- The Cluster Autoscaler (`--expander=least-waste`) picks the smallest batch group that fits each pending pod. The r7i groups have more memory per CPU.
- The template has no GPU node groups.

```bash
kubectl get nodes -L node.kubernetes.io/pool
```

The chart creates the `gp3` StorageClass (default class, EBS CSI) when `environment: aws`. Do not create it yourself (see [Troubleshooting](#troubleshooting)).

---

## Step 2: Create EFS filesystem and StorageClass

EFS is the RWX shared workspace: jobs read inputs and write outputs here.

```bash
VPC_ID=$(aws eks describe-cluster --name $CLUSTER_NAME \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)
CIDR_BLOCK=$(aws ec2 describe-vpcs --vpc-ids $VPC_ID \
  --query "Vpcs[0].CidrBlock" --output text)

# Security group: NFS from the VPC
SG_ID=$(aws ec2 create-security-group \
  --group-name ${CLUSTER_NAME}-efs-sg \
  --description "EFS security group for ${CLUSTER_NAME}" \
  --vpc-id $VPC_ID \
  --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress \
  --group-id $SG_ID \
  --protocol tcp \
  --port 2049 \
  --cidr $CIDR_BLOCK

EFS_ID=$(aws efs create-file-system \
  --performance-mode generalPurpose \
  --throughput-mode elastic \
  --encrypted \
  --tags Key=Name,Value=${CLUSTER_NAME}-workspace \
  --query 'FileSystemId' --output text)
echo "EFS Filesystem ID: $EFS_ID"

# One mount target per cluster subnet
SUBNET_IDS=$(aws eks describe-cluster --name $CLUSTER_NAME \
  --query "cluster.resourcesVpcConfig.subnetIds" --output text)

for SUBNET_ID in $SUBNET_IDS; do
  aws efs create-mount-target \
    --file-system-id $EFS_ID \
    --subnet-id $SUBNET_ID \
    --security-groups $SG_ID 2>/dev/null || true
done

sleep 30   # mount targets become available
```

### EFS StorageClass

The chart creates the StorageClass. Do not create it yourself. With `environment: aws` and `storage.workspace.efs.fileSystemId` set (Step 10), the chart renders:

| StorageClass | Provisioner | Parameters |
|--------------|-------------|------------|
| `efs-platforma` | `efs.csi.aws.com` | `provisioningMode: efs-ap`, `fileSystemId`, `directoryPerms: "755"`, `uid: "1010"`, `gid: "1010"`, `basePath: "/dynamic"` |

With `storage.workspace.efs.enabled: true`, the chart creates a dynamic RWX workspace PVC on it (kept on uninstall, `helm.sh/resource-policy: keep`). The access point enforces UID/GID 1010, Platforma's non-root user, so no chown job is needed.

---

## Step 3: Install Cluster Autoscaler

IAM policy scoped to the ASGs that carry the EKS auto-tag `eks:cluster-name`, bound to the service account through IRSA. The same tag drives auto-discovery.

```bash
cat > /tmp/cluster-autoscaler-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "autoscaling:DescribeAutoScalingGroups",
        "autoscaling:DescribeAutoScalingInstances",
        "autoscaling:DescribeLaunchConfigurations",
        "autoscaling:DescribeScalingActivities",
        "autoscaling:DescribeTags",
        "ec2:DescribeImages",
        "ec2:DescribeInstanceTypes",
        "ec2:DescribeLaunchTemplateVersions",
        "ec2:GetInstanceTypesFromInstanceRequirements",
        "eks:DescribeNodegroup"
      ],
      "Resource": ["*"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "autoscaling:SetDesiredCapacity",
        "autoscaling:TerminateInstanceInAutoScalingGroup"
      ],
      "Resource": ["*"],
      "Condition": {
        "StringEquals": {
          "autoscaling:ResourceTag/eks:cluster-name": "${CLUSTER_NAME}"
        }
      }
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name ${CLUSTER_NAME}-autoscaler-policy \
  --policy-document file:///tmp/cluster-autoscaler-policy.json

eksctl create iamserviceaccount \
  --cluster=$CLUSTER_NAME \
  --namespace=kube-system \
  --name=cluster-autoscaler \
  --attach-policy-arn=arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-autoscaler-policy \
  --approve
```

### Install via Helm

```bash
helm repo add autoscaler https://kubernetes.github.io/autoscaler
helm repo update

helm install cluster-autoscaler autoscaler/cluster-autoscaler \
  --version 9.56.0 \
  --namespace kube-system \
  --set autoDiscovery.clusterName=$CLUSTER_NAME \
  --set "autoDiscovery.tags[0]=eks:cluster-name=$CLUSTER_NAME" \
  --set awsRegion=$AWS_REGION \
  --set image.tag=v1.35.0 \
  --set rbac.serviceAccount.create=false \
  --set rbac.serviceAccount.name=cluster-autoscaler \
  --set extraArgs.scale-down-delay-after-add=10m \
  --set extraArgs.scale-down-unneeded-time=10m \
  --set extraArgs.scale-down-utilization-threshold=0.5 \
  --set extraArgs.expander=least-waste \
  --set extraArgs.max-node-provision-time=5m \
  --set extraArgs.initial-node-group-backoff-duration=1m \
  --set extraArgs.max-node-group-backoff-duration=5m \
  --set extraArgs.enable-provisioning-requests=true \
  --set extraArgs.kube-api-content-type=application/json \
  --atomic --timeout 5m
```

### Grant ProvisioningRequest RBAC

The chart's ClusterRole lacks ProvisioningRequest and PodTemplate permissions. The binding subject is the `cluster-autoscaler` service account in `kube-system`.

```bash
kubectl apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: cluster-autoscaler-provisioning-requests
rules:
  - apiGroups: ["autoscaling.x-k8s.io"]
    resources: ["provisioningrequests", "provisioningrequests/status"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: [""]
    resources: ["podtemplates"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: cluster-autoscaler-provisioning-requests
subjects:
  - kind: ServiceAccount
    name: cluster-autoscaler
    namespace: kube-system
roleRef:
  kind: ClusterRole
  name: cluster-autoscaler-provisioning-requests
  apiGroup: rbac.authorization.k8s.io
EOF
```

`roleRef` is immutable. If a binding with this name already points to another ClusterRole, `kubectl apply` fails with "cannot change roleRef": delete the binding and apply again.

### Configuration options

| Setting | Production | Dev/Test | Description |
|---------|------------|----------|-------------|
| `scale-down-delay-after-add` | 10m | 2m | Wait after scale-up before considering scale-down |
| `scale-down-unneeded-time` | 10m | 2m | Time a node must be unneeded before removal |
| `scale-down-utilization-threshold` | 0.5 | 0.5 | Scale down below this utilization |
| `expander` | least-waste | least-waste | Node group choice strategy |
| `max-node-provision-time` | 5m | 5m | Max wait for a node to become ready (default 15m is too long for EKS) |
| `initial-node-group-backoff-duration` | 1m | 1m | Initial backoff after a failed scale-up (default 5m) |
| `max-node-group-backoff-duration` | 5m | 5m | Max backoff after repeated failures (default 30m) |
| `enable-provisioning-requests` | true | true | ProvisioningRequest API for Kueue (prevents resource fragmentation) |
| `kube-api-content-type` | application/json | application/json | Required for CRD status updates (CA bug [#8855](https://github.com/kubernetes/autoscaler/issues/8855)) |

```bash
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-cluster-autoscaler
```

---

## Step 4: Install External DNS

Install External DNS **before** the ALB Controller. The ALB Controller's mutating webhook can block External DNS Service creation.

```bash
cat > /tmp/external-dns-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ChangeRecords",
      "Effect": "Allow",
      "Action": ["route53:ChangeResourceRecordSets"],
      "Resource": "arn:aws:route53:::hostedzone/${HOSTED_ZONE_ID}"
    },
    {
      "Sid": "ListZones",
      "Effect": "Allow",
      "Action": [
        "route53:ListHostedZones",
        "route53:ListResourceRecordSets",
        "route53:ListTagsForResource"
      ],
      "Resource": "*"
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name ${CLUSTER_NAME}-external-dns-policy \
  --policy-document file:///tmp/external-dns-policy.json

eksctl create iamserviceaccount \
  --cluster=$CLUSTER_NAME \
  --namespace=kube-system \
  --name=external-dns \
  --attach-policy-arn=arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-external-dns-policy \
  --approve
```

### Install via Helm

```bash
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/
helm repo update

helm install external-dns external-dns/external-dns \
  --version 1.20.0 \
  -n kube-system \
  --set serviceAccount.create=false \
  --set serviceAccount.name=external-dns \
  --set "extraArgs[0]=--zone-id-filter=$HOSTED_ZONE_ID" \
  --set policy=sync \
  --set registry=txt \
  --set txtOwnerId=$CLUSTER_NAME \
  --atomic --timeout 3m

kubectl get pods -n kube-system -l app.kubernetes.io/name=external-dns
```

---

## Step 5: Install AWS Load Balancer Controller

Provisions the ALB for the Ingress. Install it after External DNS (Step 4).

```bash
curl -so /tmp/alb-iam-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.0.0/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name ${CLUSTER_NAME}-alb-controller-policy \
  --policy-document file:///tmp/alb-iam-policy.json

eksctl create iamserviceaccount \
  --cluster=$CLUSTER_NAME \
  --namespace=kube-system \
  --name=aws-load-balancer-controller \
  --attach-policy-arn=arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-alb-controller-policy \
  --approve
```

### Install via Helm

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo update

VPC_ID=$(aws eks describe-cluster --name $CLUSTER_NAME \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)

helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --version 3.0.0 \
  -n kube-system \
  --set clusterName=$CLUSTER_NAME \
  --set region=$AWS_REGION \
  --set vpcId=$VPC_ID \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --atomic --timeout 5m

kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
```

---

## Step 6: Create S3 bucket and IRSA roles

The chart creates two service accounts: `platforma` (server) and `platforma-jobs` (jobs). You create an IRSA role for each here and pass their ARNs in Step 10. Only the server role gets S3 access. The jobs role gets no policy: the backend moves all data between the workspace and the buckets, so job pods need no AWS rights. To give jobs rights anyway, attach your own policy to the jobs role.

```bash
# LocationConstraint must be omitted in us-east-1
if [ "$AWS_REGION" = "us-east-1" ]; then
  aws s3api create-bucket --bucket $S3_BUCKET --region $AWS_REGION
else
  aws s3api create-bucket \
    --bucket $S3_BUCKET \
    --region $AWS_REGION \
    --create-bucket-configuration LocationConstraint=$AWS_REGION
fi

aws s3api put-public-access-block \
  --bucket $S3_BUCKET \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket $S3_BUCKET \
  --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

# The S3 policy of the server service account
cat > /tmp/platforma-s3-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ListBucket",
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:ListBucketMultipartUploads"],
      "Resource": "arn:aws:s3:::${S3_BUCKET}"
    },
    {
      "Sid": "ReadWriteObjects",
      "Effect": "Allow",
      "Action": [
        "s3:GetObject", "s3:PutObject", "s3:DeleteObject",
        "s3:GetObjectAttributes",
        "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::${S3_BUCKET}/*"
    }
  ]
}
EOF

aws iam create-policy \
  --policy-name ${CLUSTER_NAME}-platforma-s3-access \
  --policy-document file:///tmp/platforma-s3-policy.json

kubectl create namespace $PLATFORMA_NAMESPACE 2>/dev/null || true

OIDC_ISSUER=$(aws eks describe-cluster --name $CLUSTER_NAME \
  --query "cluster.identity.oidc.issuer" --output text | sed 's|https://||')
OIDC_PROVIDER_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/${OIDC_ISSUER}"

# One IRSA role per service account
for SA in platforma platforma-jobs; do
  cat > /tmp/${SA}-trust.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Federated": "${OIDC_PROVIDER_ARN}"},
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "${OIDC_ISSUER}:sub": "system:serviceaccount:${PLATFORMA_NAMESPACE}:${SA}",
        "${OIDC_ISSUER}:aud": "sts.amazonaws.com"
      }
    }
  }]
}
EOF
  aws iam create-role \
    --role-name ${CLUSTER_NAME}-${SA}-irsa \
    --assume-role-policy-document file:///tmp/${SA}-trust.json
done

# S3 access for the server only; the jobs role has no policy
aws iam attach-role-policy \
  --role-name ${CLUSTER_NAME}-platforma-irsa \
  --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-platforma-s3-access

PLATFORMA_ROLE_ARN=$(aws iam get-role --role-name ${CLUSTER_NAME}-platforma-irsa --query 'Role.Arn' --output text)
PLATFORMA_JOBS_ROLE_ARN=$(aws iam get-role --role-name ${CLUSTER_NAME}-platforma-jobs-irsa --query 'Role.Arn' --output text)
echo "Platforma role ARN:      $PLATFORMA_ROLE_ARN"
echo "Platforma jobs role ARN: $PLATFORMA_JOBS_ROLE_ARN"
```

---

## Step 7: Request ACM certificate

The Desktop App requires TLS.

```bash
CERT_ARN=$(aws acm request-certificate \
  --domain-name $DOMAIN_NAME \
  --validation-method DNS \
  --region $AWS_REGION \
  --query 'CertificateArn' --output text)
echo "Certificate ARN: $CERT_ARN"

sleep 5   # ACM generates the validation record

VALIDATION=$(aws acm describe-certificate --certificate-arn $CERT_ARN \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord' --output json)
VALIDATION_NAME=$(echo $VALIDATION | python3 -c "import sys,json; print(json.load(sys.stdin)['Name'])")
VALIDATION_VALUE=$(echo $VALIDATION | python3 -c "import sys,json; print(json.load(sys.stdin)['Value'])")

aws route53 change-resource-record-sets \
  --hosted-zone-id $HOSTED_ZONE_ID \
  --change-batch "{
    \"Changes\": [{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${VALIDATION_NAME}\",
        \"Type\": \"CNAME\",
        \"TTL\": 300,
        \"ResourceRecords\": [{\"Value\": \"${VALIDATION_VALUE}\"}]
      }
    }]
  }"

# Typically 2-5 minutes
aws acm wait certificate-validated --certificate-arn $CERT_ARN
echo "Certificate validated: $CERT_ARN"
```

---

## Step 8: Install Kueue With AppWrapper Support

### Install ProvisioningRequest CRD

Kueue uses it to ask the Cluster Autoscaler whether pods can be scheduled before it admits a workload. Neither the CA chart nor the Kueue chart bundles it.

```bash
CA_VERSION="1.35.0"  # must match the Cluster Autoscaler image.tag (Step 3)
kubectl apply --server-side -f https://raw.githubusercontent.com/kubernetes/autoscaler/cluster-autoscaler-${CA_VERSION}/cluster-autoscaler/apis/config/crd/autoscaling.x-k8s.io_provisioningrequests.yaml
```

### Install Kueue

```bash
helm install kueue oci://registry.k8s.io/kueue/charts/kueue \
  --version 0.16.1 \
  -n kueue-system --create-namespace \
  -f kueue-values.yaml

kubectl wait --for=condition=Available deployment/kueue-controller-manager \
  -n kueue-system --timeout=120s
```

### Install AppWrapper CRD and controller

AppWrapper ships separately from Kueue. Install the MiLaboratories build: upstream v1.2.3 plus the fixes listed in [MILAB.md](https://github.com/milaboratory/appwrapper/blob/milab/MILAB.md).

```bash
kubectl apply --server-side -f https://github.com/milaboratory/appwrapper/releases/download/v1.2.3-milab.1/install.yaml

kubectl wait --for=condition=Available deployment/appwrapper-controller-manager \
  -n appwrapper-system --timeout=120s
```

Delete the AppWrapper webhooks. The mutating webhook writes IAM ARNs into label values, and `:` is invalid in a Kubernetes label:

```bash
kubectl delete validatingwebhookconfiguration appwrapper-validating-webhook-configuration --ignore-not-found
kubectl delete mutatingwebhookconfiguration appwrapper-mutating-webhook-configuration --ignore-not-found
```

Set the controller config. The controller reads it only at start, so restart it:

```bash
kubectl apply --server-side --force-conflicts -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: appwrapper-operator-config
  namespace: appwrapper-system
data:
  config.yaml: |
    controllerManager:
      health:
        bindAddress: ":8081"
      metrics:
        bindAddress: ":8443"
      leaderElection: true
    appwrapper:
      maxConcurrentReconciles: 8
      faultTolerance:
        admissionGracePeriod: 300000000000   # 5m, in nanoseconds
EOF
kubectl rollout restart deployment/appwrapper-controller-manager -n appwrapper-system
```

The CloudFormation stack makes these changes in the release `install.yaml` before it applies it:

| Change | Value in the stack | Why |
|--------|--------------------|-----|
| Controller image | `containers.pl-open.science/milaboratories/pl-containers:appwrapper-v1.2.3-milab.1@sha256:17bd6b488f3455a926ae5925ffffebfb740e68785a08f3370ea4ea392152dd35` instead of `quay.io/milaboratories/pl-containers:appwrapper-v1.2.3-milab.1` | The same image, pinned by digest, through the proxy of quay.io. |
| `maxConcurrentReconciles` | `8` (upstream 1) | One reconcile worker falls behind in a burst of jobs and creates Jobs late. |
| `faultTolerance.admissionGracePeriod` | `300000000000` (5m; upstream 1m) | The time for the pods of a job to appear and start. It must not be longer than `warmupGracePeriod` (default 5m). |
| Controller memory | limit `1Gi`, request `256Mi` (upstream 128Mi / 64Mi) | The controller caches every AppWrapper, Job and Pod it watches, so memory grows with the queue. |

Apply the same changes for production use.

```bash
kubectl get pods -n kueue-system
kubectl get pods -n appwrapper-system
kubectl get crd appwrappers.workload.codeflare.dev
```

---

## Step 9: Create secrets

### Step 9a: Create license secret

```bash
kubectl create secret generic platforma-license \
  -n $PLATFORMA_NAMESPACE \
  --from-literal=MI_LICENSE="$MI_LICENSE"
```

### Step 9b: Create master secret

The chart requires the Secret `platforma-master-secret` (key `master-secret`) before install. It is the root key for encryption of sensitive data in the platform DB and for signing user sessions and resource signatures.

> **Rotating this secret invalidates all DB-encrypted secrets and all client sessions.** Keep it in SSM Parameter Store so re-deploys reuse it.

The script below does what the CloudFormation deployer does: reuse the SSM value if one exists, otherwise generate 32 random bytes (base64) and store them.

Terraform path: stage the same SSM parameter and pass its name as `master_secret_ssm_parameter_name`. The module creates the Kubernetes Secret. See [`aws/terraform/README.md`](../terraform/README.md#step-2--pre-stage-the-master-secret).

```bash
# SecureString: needs --with-decryption. Empty on a miss.
MASTER_SECRET=$(aws ssm get-parameter \
  --name "/${CLUSTER_NAME}/platforma/master-secret" \
  --with-decryption \
  --region $AWS_REGION \
  --query Parameter.Value --output text 2>/dev/null || true)

if [ -z "$MASTER_SECRET" ]; then
  MASTER_SECRET=$(openssl rand -base64 32)
  aws ssm put-parameter \
    --name "/${CLUSTER_NAME}/platforma/master-secret" \
    --type SecureString \
    --value "$MASTER_SECRET" \
    --region $AWS_REGION
fi

kubectl create secret generic platforma-master-secret \
  -n $PLATFORMA_NAMESPACE \
  --from-literal=master-secret="$MASTER_SECRET" \
  --dry-run=client -o yaml | kubectl apply -f -
```

---

## Step 10: Install Platforma

Base values come from `values-aws-s3.yaml`. The `--set` flags use outputs of Steps 2, 6 and 7.

In a new shell, recover the session variables first:

```bash
S3_BUCKET=$(aws s3api list-buckets \
  --query "Buckets[?starts_with(Name, 'platforma-${CLUSTER_NAME}-')].Name | [0]" --output text)
EFS_ID=$(aws efs describe-file-systems \
  --query "FileSystems[?Tags[?Key=='Name'&&Value=='${CLUSTER_NAME}-workspace']].FileSystemId" --output text)
PLATFORMA_ROLE_ARN=$(aws iam get-role --role-name ${CLUSTER_NAME}-platforma-irsa --query 'Role.Arn' --output text)
PLATFORMA_JOBS_ROLE_ARN=$(aws iam get-role --role-name ${CLUSTER_NAME}-platforma-jobs-irsa --query 'Role.Arn' --output text)
CERT_ARN=$(aws acm list-certificates \
  --query "CertificateSummaryList[?DomainName=='${DOMAIN_NAME}'].CertificateArn" --output text)
```

The example uses inline htpasswd credentials: the chart creates a bcrypt-hashed htpasswd Secret. **Replace `changeme` with a strong password.** Alternatives: your own Secret via `auth.htpasswd.secretName`, LDAP, SSO (below), or several sources at once with `auth.providers` ([multiprovider-auth.md](../../multiprovider-auth.md)).

```bash
helm install platforma oci://ghcr.io/milaboratory/platforma-helm/platforma \
  --version $PLATFORMA_VERSION \
  -n $PLATFORMA_NAMESPACE \
  -f values-aws-s3.yaml \
  --set storage.workspace.efs.fileSystemId=$EFS_ID \
  --set storage.main.s3.bucket=$S3_BUCKET \
  --set storage.main.s3.region=$AWS_REGION \
  --set auth.htpasswd.credentials[0].username=platforma \
  --set auth.htpasswd.credentials[0].password=changeme \
  --set masterSecret.secretName=platforma-master-secret \
  --set masterSecret.secretKey=master-secret \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$PLATFORMA_ROLE_ARN" \
  --set "jobServiceAccount.annotations.eks\.amazonaws\.com/role-arn=$PLATFORMA_JOBS_ROLE_ARN" \
  --set ingress.enabled=true \
  --set ingress.className=alb \
  --set ingress.host=$DOMAIN_NAME \
  --set ingress.tls.enabled=true \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/scheme"=internet-facing \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/target-type"=ip \
  --set-json 'ingress.annotations."alb\.ingress\.kubernetes\.io/listen-ports"=[{"HTTPS":443}]' \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/certificate-arn"=$CERT_ARN \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/backend-protocol-version"=GRPC \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/healthcheck-path"=/grpc.health.v1.Health/Check \
  --set ingress.annotations."alb\.ingress\.kubernetes\.io/success-codes"=0 \
  --atomic --timeout 15m
```

> **ProvisioningRequest**: the chart creates ProvisioningRequest admission checks, so Kueue admits a workload only when the Cluster Autoscaler can schedule it. This needs the CRD (Step 8), `--enable-provisioning-requests=true` and `--kube-api-content-type=application/json` on the Cluster Autoscaler, and the ProvisioningRequest RBAC (both Step 3).

> **Job images from other registries**: backend 4.2.0+ runs only images from trusted registries, matched by host. The default Platforma registry and `--default-docker-registry` targets are always trusted. Add others with `--trusted-docker-registry=<host>` in `app.extraArgs`.

```bash
kubectl get pods,pvc,ingress -n $PLATFORMA_NAMESPACE
kubectl get clusterqueues
kubectl get localqueues -n $PLATFORMA_NAMESPACE
```

### SSO (OIDC) instead of htpasswd

Replace the two `auth.htpasswd.*` lines with the `auth.sso.*` block. A public/native OAuth client needs only the issuer and client id:

```bash
  --set auth.sso.issuer=https://idp.example.com/oidc \
  --set auth.sso.clientId=<client-id> \
```

| Need | Setting |
|------|---------|
| Confidential client (Google requires one) | `auth.sso.clientSecret.secretName` (key `auth.sso.clientSecret.secretKey`, default `client-secret`) |
| Google refresh token | `auth.sso.accessType=offline` |
| Scopes, audience, claims, prompt | `auth.sso.scopes`, `auth.sso.resource`, `auth.sso.userIdClaim`, `auth.sso.groupsClaim`, `auth.sso.prompt` |
| `subject-token-source`, `jwt-algorithm`, `redirect-port` | `app.extraArgs` |

Empty settings use backend defaults. The same settings as flags:

```yaml
app:
  extraArgs:
    - "--sso-idp-scopes=openid profile email"
    - "--sso-idp-resource=https://my-app.example.com/api/"
    - "--sso-idp-user-id-claim=email"
    - "--sso-idp-groups-claim=groups"
```

> **Switching an existing instance's auth method (for example LDAP→SSO) is a manual operation.** See the [LDAP→SSO migration runbook](../../ldap-to-sso-migration.md). It carries identity-remap, lockout and session-loss risks.

---

## Step 11: Connect from Desktop App

In the Desktop App, add a connection to `https://<DOMAIN_NAME>` and log in as `platforma` with the password from Step 10. Next steps: [After installation](https://docs.platforma.bio/installation/kubernetes/after-installation).

Before DNS propagates, use a port-forward:

```bash
kubectl port-forward svc/platforma -n $PLATFORMA_NAMESPACE 6345:6345
# Desktop App → localhost:6345
```

---

## Verification checklist

```bash
kubectl get nodes -L node.kubernetes.io/pool
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-cluster-autoscaler
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl get pods -n kube-system -l app.kubernetes.io/name=external-dns
kubectl get pods -n kueue-system
kubectl get pods -n appwrapper-system
kubectl get crd appwrappers.workload.codeflare.dev
kubectl get resourceflavors,clusterqueues,localqueues --all-namespaces
kubectl get pods,pvc,ingress -n $PLATFORMA_NAMESPACE
```

---

## Troubleshooting

| Symptom | Cause / fix |
|---------|-------------|
| `helm install` fails: StorageClass `gp3` or `efs-platforma` "exists and cannot be imported into the current release" | With `environment: aws` the chart owns both StorageClasses. Delete the existing one, or let Helm adopt it: label `app.kubernetes.io/managed-by=Helm`, annotations `meta.helm.sh/release-name=platforma` and `meta.helm.sh/release-namespace=$PLATFORMA_NAMESPACE`. |
| Platforma pod `Pending` | The `platforma` node group is missing, or the database PV is in another AZ than the node. |
| Job admitted by Kueue but pod `Pending` forever | The job requests more than a node's allocatable. Keep `kueue.maxJobResources` (default 62 vCPU / 484Gi in `values-aws-s3.yaml`) within your largest batch node. |
| `kubectl apply` of the CA RBAC fails with "cannot change roleRef" | Delete the existing `cluster-autoscaler-provisioning-requests` ClusterRoleBinding and apply again. |

---

## Cleanup

In a new shell, set the [Configuration](#configuration) variables first, except `S3_BUCKET` (it would get a new random suffix). Then recover:

```bash
S3_BUCKET=$(aws s3api list-buckets \
  --query "Buckets[?starts_with(Name, 'platforma-${CLUSTER_NAME}-')].Name | [0]" --output text)
EFS_ID=$(aws efs describe-file-systems \
  --query "FileSystems[?Tags[?Key=='Name'&&Value=='${CLUSTER_NAME}-workspace']].FileSystemId" --output text)
SG_ID=$(aws ec2 describe-security-groups \
  --filters "Name=group-name,Values=${CLUSTER_NAME}-efs-sg" \
  --query 'SecurityGroups[0].GroupId' --output text)
CERT_ARN=$(aws acm list-certificates \
  --query "CertificateSummaryList[?DomainName=='${DOMAIN_NAME}'].CertificateArn" --output text)
```

```bash
# Helm releases
helm uninstall platforma -n $PLATFORMA_NAMESPACE
helm uninstall external-dns -n kube-system
helm uninstall aws-load-balancer-controller -n kube-system
helm uninstall kueue -n kueue-system
helm uninstall cluster-autoscaler -n kube-system
kubectl delete -f https://github.com/milaboratory/appwrapper/releases/download/v1.2.3-milab.1/install.yaml

# The workspace, database and logs PVCs have helm.sh/resource-policy: keep and survive the uninstall
kubectl delete pvc -n $PLATFORMA_NAMESPACE --all

# EFS
for MT_ID in $(aws efs describe-mount-targets --file-system-id $EFS_ID \
  --query 'MountTargets[*].MountTargetId' --output text); do
  aws efs delete-mount-target --mount-target-id $MT_ID
done
sleep 60
aws efs delete-file-system --file-system-id $EFS_ID
aws ec2 delete-security-group --group-id $SG_ID

# S3 bucket (uncomment to remove data)
# aws s3 rb s3://${S3_BUCKET} --force

# Master secret (uncomment to destroy the root key permanently: invalidates
# all DB-encrypted secrets, sessions and resource signatures. A re-deploy with
# the same cluster name then generates a fresh value.)
# aws ssm delete-parameter --name "/${CLUSTER_NAME}/platforma/master-secret" --region $AWS_REGION

# ACM certificate
# aws acm delete-certificate --certificate-arn $CERT_ARN

# IAM: eksctl-managed service accounts (controllers)
eksctl delete iamserviceaccount --cluster=$CLUSTER_NAME --namespace=kube-system --name=cluster-autoscaler
eksctl delete iamserviceaccount --cluster=$CLUSTER_NAME --namespace=kube-system --name=aws-load-balancer-controller
eksctl delete iamserviceaccount --cluster=$CLUSTER_NAME --namespace=kube-system --name=external-dns

# IAM: Platforma IRSA roles
aws iam detach-role-policy \
  --role-name ${CLUSTER_NAME}-platforma-irsa \
  --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-platforma-s3-access
for SA in platforma platforma-jobs; do
  aws iam delete-role --role-name ${CLUSTER_NAME}-${SA}-irsa
done

# IAM policies
aws iam delete-policy --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-autoscaler-policy
aws iam delete-policy --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-alb-controller-policy
aws iam delete-policy --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-external-dns-policy
aws iam delete-policy --policy-arn arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${CLUSTER_NAME}-platforma-s3-access

# Cluster
eksctl delete cluster --name $CLUSTER_NAME
```
