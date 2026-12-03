# =============================================================================
# In-cluster controllers
# =============================================================================
# Reproduces the CodeBuild HelmDeployer steps from cloudformation-eks-1-35.yaml
# declaratively:
#   1. ProvisioningRequest CRD  (kubectl_manifest from the autoscaler release)
#   2. Kueue + AppWrapper        (Helm OCI + verified multi-doc install.yaml of
#                                 the MiLaboratories build)
#   3. Cluster Autoscaler        (Helm + ProvisioningRequest RBAC)
#   4. External DNS              (Helm, ingress-gated)
#   5. ALB Controller            (Helm, ingress-gated, after External DNS)
#
# Versions are duplicated from the CloudFormation template; keep them in sync.
# =============================================================================

locals {
  kubernetes_version = "1.35"

  kueue_version              = "0.16.1"
  appwrapper_version         = "v1.2.3-milab.1"
  cluster_autoscaler_version = "9.56.0"
  external_dns_version       = "1.20.0"
  alb_controller_version     = "3.0.0"

  # SHA-256 of the AppWrapper install.yaml for appwrapper_version. A re-tagged
  # release or a tampered download changes this and fails the apply before any
  # manifest reaches the cluster. Recompute on version bump: curl -fsSL <url> | sha256sum
  appwrapper_install_sha256 = "a20ffbf9e87de6ec54d807ed2855c4790ab09a820e647758771070995d4ba09f"

  provisioning_request_crd_url = "https://raw.githubusercontent.com/kubernetes/autoscaler/cluster-autoscaler-${local.kubernetes_version}.0/cluster-autoscaler/apis/config/crd/autoscaling.x-k8s.io_provisioningrequests.yaml"
  # The release of our fork (github.com/milaboratory/appwrapper, branch milab):
  # upstream v1.2.3 plus the fixes listed in its MILAB.md.
  appwrapper_install_url = "https://github.com/milaboratory/appwrapper/releases/download/${local.appwrapper_version}/install.yaml"

  cluster_vpc_id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

# Namespace shared by Platforma and the in-cluster controllers (CA, External
# DNS, ALB). Created here (not via helm create_namespace) so multiple releases
# can target it without racing, and so it exists even when deploy_platforma=false.
resource "kubernetes_namespace" "platforma" {
  metadata {
    name = var.platforma_namespace
  }
}

# -----------------------------------------------------------------------------
# 1. ProvisioningRequest CRD — must exist before Kueue starts (Kueue only wires
#    up its provisioning controller if the CRD is present at boot) and before
#    the Cluster Autoscaler runs with --enable-provisioning-requests.
# -----------------------------------------------------------------------------
data "http" "provisioning_request_crd" {
  url = local.provisioning_request_crd_url
}

resource "kubectl_manifest" "provisioning_request_crd" {
  yaml_body         = data.http.provisioning_request_crd.response_body
  server_side_apply = true
}

# -----------------------------------------------------------------------------
# 2a. Kueue (OCI chart). featureGates.AppWrapper wires Kueue to admit the
#     AppWrapper framework installed below.
# -----------------------------------------------------------------------------
resource "helm_release" "kueue" {
  name             = "kueue"
  repository       = "oci://registry.k8s.io/kueue/charts"
  chart            = "kueue"
  version          = local.kueue_version
  namespace        = "kueue-system"
  create_namespace = true

  atomic  = true
  timeout = 300

  values = [yamlencode({
    controllerManager = {
      manager = {
        resources = {
          limits   = { cpu = "500m", memory = "1Gi" }
          requests = { cpu = "100m", memory = "512Mi" }
        }
      }
    }
    featureGates = {
      AppWrapper      = true
      ProvisioningACC = true
    }
    integrations = {
      frameworks = [
        "batch/job",
        "jobset.x-k8s.io/jobset",
        "workload.codeflare.dev/appwrapper",
      ]
      podOptions = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "NotIn"
            values   = ["kube-system", "kueue-system"]
          }]
        }
      }
    }
    metrics = {
      enableClusterQueueResources = true
    }
  })]

  depends_on = [kubectl_manifest.provisioning_request_crd]
}

# -----------------------------------------------------------------------------
# 2b. AppWrapper — applied from the multi-doc install.yaml of the MiLaboratories
#     release after a SHA-256 integrity gate. The validating/mutating webhook
#     configurations are filtered out (CF deletes them post-install): Platforma
#     drives AppWrapper through Kueue and the admission webhooks are unwanted.
# -----------------------------------------------------------------------------
data "http" "appwrapper_install" {
  url = local.appwrapper_install_url
}

resource "terraform_data" "appwrapper_verified" {
  input = local.appwrapper_install_sha256

  lifecycle {
    precondition {
      condition     = sha256(data.http.appwrapper_install.response_body) == local.appwrapper_install_sha256
      error_message = "AppWrapper install.yaml SHA-256 mismatch for ${local.appwrapper_version}. The release may have been re-published (verify and update appwrapper_install_sha256 in controllers.tf) or the download was tampered with."
    }

    # A replace() that matches nothing fails silently, which would leave the
    # buggy upstream controller running while the configuration claims
    # otherwise. Fail loudly instead. The upstream reference appears exactly
    # once, on the manager container. A precondition rather than a
    # postcondition: nothing here inspects this resource's own result, only the
    # manifest fetched above, so the check belongs before the resource is
    # created — alongside the integrity gate it depends on.
    precondition {
      condition     = var.appwrapper_image == "" || length(split(local.appwrapper_upstream_image, data.http.appwrapper_install.response_body)) == 2
      error_message = "var.appwrapper_image is set, but '${local.appwrapper_upstream_image}' was not found exactly once in the upstream install.yaml, so the image override would not apply as intended. Upstream may have changed how the image is referenced at ${local.appwrapper_version}."
    }

    # Same reasoning for the controller resources block.
    precondition {
      condition     = length(split(local.appwrapper_upstream_resources, data.http.appwrapper_install.response_body)) == 2
      error_message = "The AppWrapper controller resources block was not found exactly once in the upstream install.yaml, so the memory override would not apply. Upstream likely changed the manager container's requests or limits at ${local.appwrapper_version} — compare against local.appwrapper_upstream_resources and update it."
    }

    # Same reasoning for the operator config and the pod annotation anchors.
    precondition {
      condition     = length(split(local.appwrapper_config_anchor, data.http.appwrapper_install.response_body)) == 2
      error_message = "'${local.appwrapper_config_anchor}' was not found exactly once in the AppWrapper install.yaml, so the operator config (maxConcurrentReconciles, admissionGracePeriod) would not apply. The ConfigMap appwrapper-operator-config changed at ${local.appwrapper_version} — update local.appwrapper_config_anchor."
    }
    precondition {
      condition     = length(split(local.appwrapper_annotation_anchor, data.http.appwrapper_install.response_body)) == 2
      error_message = "'${local.appwrapper_annotation_anchor}' was not found exactly once in the AppWrapper install.yaml, so a config change would not restart the controller. The Deployment changed at ${local.appwrapper_version} — update local.appwrapper_annotation_anchor."
    }
  }
}

# Substitute the controller image (see var.appwrapper_image), raise the
# controller's memory (see var.appwrapper_controller_memory_limit), and add our
# operator config. The SHA-256 assertion above runs against the ORIGINAL response
# body, so the release is verified before anything is rewritten — we only
# substitute once the manifest is known-good. Everything else in the install
# (CRDs, RBAC, namespace) is applied exactly as the release ships it.
locals {
  # The image reference in the release install.yaml (by tag only).
  appwrapper_upstream_image = "quay.io/milaboratories/pl-containers:appwrapper-${local.appwrapper_version}"

  # Operator config added to the ConfigMap appwrapper-operator-config, after the
  # last line of its controllerManager section. The controller reads durations
  # as integers in nanoseconds (Go time.Duration in JSON).
  # - maxConcurrentReconciles: one reconcile worker (upstream default) falls
  #   behind in a burst of job submissions and creates Jobs late.
  # - admissionGracePeriod 5m (default 1m): time for the pods of a job to appear
  #   and start. It must not be longer than warmupGracePeriod (default 5m), or
  #   the controller refuses to start.
  appwrapper_config_anchor = "      leaderElection: true"
  appwrapper_config = join("\n", [
    local.appwrapper_config_anchor,
    "    appwrapper:",
    "      maxConcurrentReconciles: 8",
    "      faultTolerance:",
    "        admissionGracePeriod: 300000000000",
  ])

  # The controller reads its config only at start. A hash of the config on the
  # pod template restarts the controller when the config changes.
  appwrapper_annotation_anchor = "        kubectl.kubernetes.io/default-container: manager"
  appwrapper_annotation = join("\n", [
    local.appwrapper_annotation_anchor,
    "        milaboratories.com/operator-config-sha256: ${sha256(local.appwrapper_config)}",
  ])

  # The manager container's resources exactly as the release ships them (the
  # same as upstream).
  # Written out line by line rather than as a heredoc because the leading
  # whitespace is load-bearing — it has to match the manifest byte for byte.
  appwrapper_upstream_resources = join("\n", [
    "        resources:",
    "          limits:",
    "            cpu: \"2\"",
    "            memory: 128Mi",
    "          requests:",
    "            cpu: 100m",
    "            memory: 64Mi",
  ])

  appwrapper_patched_resources = join("\n", [
    "        resources:",
    "          limits:",
    "            cpu: \"2\"",
    "            memory: ${var.appwrapper_controller_memory_limit}",
    "          requests:",
    "            cpu: 100m",
    "            memory: ${var.appwrapper_controller_memory_request}",
  ])

  appwrapper_manifest_with_image = (
    var.appwrapper_image == ""
    ? data.http.appwrapper_install.response_body
    : replace(data.http.appwrapper_install.response_body, local.appwrapper_upstream_image, var.appwrapper_image)
  )

  appwrapper_manifest_with_resources = replace(
    local.appwrapper_manifest_with_image,
    local.appwrapper_upstream_resources,
    local.appwrapper_patched_resources,
  )

  appwrapper_manifest_body = replace(
    replace(local.appwrapper_manifest_with_resources, local.appwrapper_config_anchor, local.appwrapper_config),
    local.appwrapper_annotation_anchor,
    local.appwrapper_annotation,
  )
}

data "kubectl_file_documents" "appwrapper" {
  content = local.appwrapper_manifest_body
}

# The Deployment is applied after everything else, so a new controller pod
# starts with the new ConfigMap. Terraform applies the for_each instances in
# parallel: in one resource, an upgrade could restart the controller before
# its config is updated.
locals {
  appwrapper_deployment_key = "/apis/apps/v1/namespaces/appwrapper-system/deployments/appwrapper-controller-manager"

  appwrapper_manifests = {
    for k, v in data.kubectl_file_documents.appwrapper.manifests : k => v
    if k != local.appwrapper_deployment_key && !contains(["ValidatingWebhookConfiguration", "MutatingWebhookConfiguration"], try(yamldecode(v).kind, ""))
  }
}

resource "kubectl_manifest" "appwrapper" {
  for_each = local.appwrapper_manifests

  yaml_body         = each.value
  server_side_apply = true

  depends_on = [
    terraform_data.appwrapper_verified,
    helm_release.kueue,
  ]
}

# Existing workspaces have the Deployment in the for_each above. Move it, so
# terraform updates it in place and does not delete and create the controller.
moved {
  from = kubectl_manifest.appwrapper["/apis/apps/v1/namespaces/appwrapper-system/deployments/appwrapper-controller-manager"]
  to   = kubectl_manifest.appwrapper_deployment
}

resource "kubectl_manifest" "appwrapper_deployment" {
  yaml_body         = data.kubectl_file_documents.appwrapper.manifests[local.appwrapper_deployment_key]
  server_side_apply = true

  depends_on = [
    terraform_data.appwrapper_verified,
    kubectl_manifest.appwrapper,
  ]
}

# -----------------------------------------------------------------------------
# 3. Cluster Autoscaler (ProvisioningRequest expander). Auto-discovers node
#    groups by the eks:cluster-name tag EKS applies to managed node-group ASGs.
# -----------------------------------------------------------------------------
resource "helm_release" "cluster_autoscaler" {
  name       = "cluster-autoscaler"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = local.cluster_autoscaler_version
  namespace  = var.platforma_namespace

  atomic  = true
  timeout = 300

  values = [yamlencode({
    image = {
      tag = "v${local.kubernetes_version}.0"
    }
    autoDiscovery = {
      clusterName = var.cluster_name
      tags        = ["eks:cluster-name=${var.cluster_name}"]
    }
    awsRegion = var.region
    rbac = {
      serviceAccount = {
        create = true
        name   = "cluster-autoscaler"
        annotations = {
          "eks.amazonaws.com/role-arn" = local.autoscaler_role_arn
        }
      }
    }
    extraArgs = {
      "scale-down-delay-after-add"          = "5m"
      "scale-down-unneeded-time"            = "5m"
      "scale-down-utilization-threshold"    = "0.5"
      "expander"                            = "least-waste"
      "max-node-provision-time"             = "5m"
      "initial-node-group-backoff-duration" = "1m"
      "max-node-group-backoff-duration"     = "5m"
      "enable-provisioning-requests"        = "true"
      "kube-api-content-type"               = "application/json"
      "startup-taint"                       = "nvidia.com/gpu-not-ready"
    }
  })]

  # helm_release.kueue: Kueue's Deployment admission webhook (failurePolicy=Fail)
  # intercepts Deployments in this namespace. Until Kueue's pod is serving, those
  # creates are rejected ("no endpoints available for kueue-webhook-service"), so
  # every Deployment-creating controller here must wait for Kueue. CF gets this
  # ordering for free from sequential CodeBuild steps; Terraform parallelizes.
  depends_on = [
    kubernetes_namespace.platforma,
    kubectl_manifest.provisioning_request_crd,
    helm_release.kueue,
  ]
}

# Grant the Cluster Autoscaler access to ProvisioningRequest + PodTemplate
# objects (the CA chart's RBAC predates ProvisioningRequest support).
resource "kubernetes_cluster_role" "ca_provisioning_requests" {
  metadata {
    name = "cluster-autoscaler-provisioning-requests"
  }

  rule {
    api_groups = ["autoscaling.x-k8s.io"]
    resources  = ["provisioningrequests", "provisioningrequests/status"]
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete"]
  }

  rule {
    api_groups = [""]
    resources  = ["podtemplates"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding" "ca_provisioning_requests" {
  metadata {
    name = "cluster-autoscaler-provisioning-requests"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.ca_provisioning_requests.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = "cluster-autoscaler"
    namespace = var.platforma_namespace
  }

  depends_on = [helm_release.cluster_autoscaler]
}

# -----------------------------------------------------------------------------
# 4. External DNS (ingress only). Manages the A record for the Platforma host in
#    the configured Route53 zone. Installed before the ALB controller to avoid a
#    mutating-webhook race during the first ingress reconcile.
# -----------------------------------------------------------------------------
resource "helm_release" "external_dns" {
  count = var.ingress_enabled ? 1 : 0

  name       = "external-dns"
  repository = "https://kubernetes-sigs.github.io/external-dns/"
  chart      = "external-dns"
  version    = local.external_dns_version
  namespace  = var.platforma_namespace

  atomic  = true
  timeout = 180

  values = [yamlencode({
    policy     = "sync"
    registry   = "txt"
    txtOwnerId = var.cluster_name
    extraArgs  = ["--zone-id-filter=${var.route53_zone_id}"]
    serviceAccount = {
      create = true
      name   = "external-dns"
      annotations = {
        "eks.amazonaws.com/role-arn" = local.external_dns_role_arn
      }
    }
  })]

  # helm_release.kueue: see cluster_autoscaler — Kueue's Deployment webhook gates
  # Deployment creation in this namespace until Kueue is serving.
  depends_on = [
    kubernetes_namespace.platforma,
    helm_release.kueue,
  ]
}

# -----------------------------------------------------------------------------
# 5. AWS Load Balancer Controller (ingress only). Provisions the ALB for the
#    Platforma ingress. vpcId is read from the cluster so it never drifts.
# -----------------------------------------------------------------------------
resource "helm_release" "alb_controller" {
  count = var.ingress_enabled ? 1 : 0

  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = local.alb_controller_version
  namespace  = var.platforma_namespace

  atomic  = true
  timeout = 300

  values = [yamlencode({
    clusterName  = var.cluster_name
    region       = var.region
    vpcId        = local.cluster_vpc_id
    replicaCount = 1
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
      annotations = {
        "eks.amazonaws.com/role-arn" = local.alb_controller_role_arn
      }
    }
  })]

  depends_on = [
    kubernetes_namespace.platforma,
    helm_release.external_dns,
    helm_release.kueue, # see cluster_autoscaler — Kueue Deployment webhook gating
  ]
}
