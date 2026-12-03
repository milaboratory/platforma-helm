# =============================================================================
# Platforma module variables
# =============================================================================
# Applied AFTER the infra module. Reads cluster/storage/IAM details via data
# sources keyed on the identifiers below — pass the same values you passed to
# the infra module (project_id, cluster_name, zone, etc.) plus the discovered
# bucket/filestore names from the infra module's outputs.
# =============================================================================

# -----------------------------------------------------------------------------
# Identifiers — match the infra module
# -----------------------------------------------------------------------------

variable "project_id" {
  type        = string
  description = "GCP project ID. Must match the infra module."
}

variable "resource_name_prefix" {
  type        = string
  description = "Prefix for project-scoped resources (server/jobs service accounts). Must match the value passed to the infra module. Default 'platforma' preserves legacy naming."
  default     = "platforma"
}

variable "region" {
  type        = string
  description = "GCP region. Must match the infra module."
  default     = "europe-west1"
}

variable "zone_suffix" {
  type        = string
  description = "Zone suffix (a/b/c/d). Must match the infra module."
  default     = "b"

  validation {
    condition     = can(regex("^[a-d]$", var.zone_suffix))
    error_message = "zone_suffix must be one of: a, b, c, d."
  }
}

variable "cluster_name" {
  type        = string
  description = "GKE cluster name. Must match the infra module."
  default     = "platforma-cluster"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,24}$", var.cluster_name))
    error_message = "cluster_name must be lowercase alphanumeric with hyphens, 1-25 chars."
  }
}

variable "platforma_namespace" {
  type        = string
  description = "Kubernetes namespace for Platforma. Must match the namespace bound by the infra module's Workload Identity bindings."
  default     = "platforma"
}

variable "helm_release_name" {
  type        = string
  description = "Helm release name. Must match the infra module (it computes K8s SA names from this for Workload Identity bindings)."
  default     = "platforma"
}

variable "deployment_size" {
  type        = string
  description = "Cluster sizing profile. Must match the infra module — drives Kueue ClusterQueue sizing here, node-pool maxes there."
  default     = "small"

  validation {
    condition     = contains(["small", "medium", "large", "xlarge"], var.deployment_size)
    error_message = "deployment_size must be one of: small, medium, large, xlarge."
  }
}

# -----------------------------------------------------------------------------
# Outputs from the infra module — install.sh threads these through from
# `gcloud infra-manager deployments describe <infra-deployment> ...`.
# -----------------------------------------------------------------------------

variable "gcs_bucket" {
  type        = string
  description = "Primary GCS bucket name (from infra module output)."
}

variable "filestore_instance_name" {
  type        = string
  description = "Workspace Filestore instance name (from infra module output)."
}

# -----------------------------------------------------------------------------
# Ingress / TLS — must match the infra module's flag and domain.
# -----------------------------------------------------------------------------

variable "ingress_enabled" {
  type        = bool
  description = "Pass-through of infra module's ingress_enabled. Gates the Gateway/HTTPRoute/HealthCheckPolicy in this module."
  default     = false
}

variable "domain_name" {
  type        = string
  description = "FQDN for HTTPRoute hostname rule. Required when ingress_enabled = true."
  default     = ""
}

# -----------------------------------------------------------------------------
# Cluster controllers — Kueue + AppWrapper versions and integrity check
# -----------------------------------------------------------------------------

variable "kueue_version" {
  type        = string
  description = "Kueue Helm chart version."
  default     = "0.16.1"
}

variable "appwrapper_version" {
  type        = string
  description = "Release tag of the MiLaboratories AppWrapper build (github.com/milaboratory/appwrapper), used in the install.yaml URL. Bumping requires updating appwrapper_install_yaml_sha256 below."
  default     = "v1.2.3-milab.1"
}

variable "appwrapper_install_yaml_sha256" {
  type        = string
  description = "Expected SHA-256 of the AppWrapper install.yaml manifest pulled from the release URL."
  default     = "a20ffbf9e87de6ec54d807ed2855c4790ab09a820e647758771070995d4ba09f"

  validation {
    condition     = can(regex("^[a-f0-9]{64}$", var.appwrapper_install_yaml_sha256))
    error_message = "appwrapper_install_yaml_sha256 must be a 64-character lowercase hex SHA-256."
  }
}

variable "appwrapper_image" {
  type        = string
  description = <<-EOT
    Container image for the AppWrapper controller, substituted into the release
    install.yaml. Defaults to the MiLaboratories build v1.2.3-milab.1
    (github.com/milaboratory/appwrapper): upstream v1.2.3 plus these fixes
    (MILAB.md in that repository):

    - Before the controller fails a workload with "MissingComponent: Only found
      0 deployed components", it reads the components again from the API server.
      Its cache can be older than a Job that it has just created. Upstream fails
      the workload at once, which reaches users as a container exiting -1.
    - maxConcurrentReconciles: more than one reconcile worker.
    - A status patch carries the resourceVersion of the AppWrapper, so a
      reconcile that read an old AppWrapper cannot write over a newer status.
    - The admission and warmup grace periods start when the controller creates
      the components, not before. A busy controller no longer uses up the grace
      period and fails healthy jobs with InsufficientPodsReady.

    Pinned by digest as well as tag: the SHA-256 check in helm.tf covers the
    install.yaml, not the registry, so a republished tag would otherwise swap the
    controller out from under a restarted pod with no configuration change. The
    digest is the multi-arch image index, so platform selection still works.
    containers.pl-open.science is the proxy of quay.io.

    Set to "" to use the image of the release install.yaml unmodified
    (quay.io/milaboratories/pl-containers, by tag).
  EOT
  default     = "containers.pl-open.science/milaboratories/pl-containers:appwrapper-v1.2.3-milab.1@sha256:17bd6b488f3455a926ae5925ffffebfb740e68785a08f3370ea4ea392152dd35"
}

variable "appwrapper_controller_memory_limit" {
  type        = string
  description = <<-EOT
    Memory limit for the AppWrapper controller, substituted into the upstream
    install.yaml. Upstream ships 128Mi, which leaves no headroom: the controller
    caches every AppWrapper, Job and Pod it watches, so footprint grows with the
    size of the queue rather than staying flat. Set to the upstream value to
    apply the manifest unchanged.
  EOT
  default     = "1Gi"
}

variable "appwrapper_controller_memory_request" {
  type        = string
  description = <<-EOT
    Memory request for the AppWrapper controller, substituted into the upstream
    install.yaml. Upstream ships 64Mi. Raised so the scheduler reserves a
    realistic amount and the controller is not placed on a node it will later
    contend for memory on.
  EOT
  default     = "256Mi"
}

# -----------------------------------------------------------------------------
# Kueue per-job + queue caps (overrides; defaults derive from presets.tf)
# -----------------------------------------------------------------------------

variable "kueue_max_job_cpu" {
  type        = number
  description = "Override max vCPU per single job. null = preset default (small/medium 62, large 94, xlarge 126)."
  default     = null
}

variable "kueue_max_job_memory" {
  type        = string
  description = "Override max memory per single job. null = preset default (small/medium 484Gi on n2d-highmem-64, large 731Gi on n2d-highmem-96, xlarge 824Gi on n2-highmem-128). Must fit the allocatable of a shape in batch_machine_priorities."
  default     = null
}

# GPU job ceilings — the largest GPU node actually provisioned in this region
# (highest per-GPU VRAM, tie-break host CPU). Populated by install.sh from the
# discovered gpu_*_pools; the chart maps them to kueue.maxJobResources.gpuCpu/
# gpuRam/gpuMemory and the backend's --k8s-gpu-max-cpu/ram-request. Required by
# the chart when the GPU Kueue pool is enabled. null = fall back to the largest
# default shape (g4-standard-48) — see effective_gpu_max_job_* in presets.tf.
variable "gpu_max_job_cpu" {
  type        = number
  description = "Max vCPU per GPU job (largest provisioned GPU node's vCPU minus headroom). null = default."
  default     = null
}

variable "gpu_max_job_ram" {
  type        = string
  description = "Max RAM per GPU job (largest provisioned GPU node's allocatable RAM, e.g. 168Gi). null = default."
  default     = null
}

variable "gpu_max_job_memory" {
  type        = string
  description = "Max GPU VRAM per GPU job (largest provisioned GPU node's per-GPU VRAM, e.g. 96Gi). null = default."
  default     = null
}

variable "kueue_batch_queue_cpu" {
  type        = number
  description = "Override batch ClusterQueue CPU quota. null = computed from preset."
  default     = null
}

variable "kueue_batch_queue_memory" {
  type        = string
  description = "Override batch ClusterQueue memory quota. null = computed from preset."
  default     = null
}

variable "enable_gpu" {
  type        = bool
  description = <<-EOT
    Pass-through of the infra module's enable_gpu. When true, this module
    flips kueue.pools.gpu.enabled in the chart and sizes the GPU
    ClusterQueue admission quota from gpu_capacity in presets.tf.

    Must match the infra module's value — install.sh threads the same tfvar
    through both modules. See terraform-infra/variables.tf for the full
    description.
  EOT
  default     = true
}

variable "kueue_gpu_queue_cpu" {
  type        = number
  description = "Override GPU ClusterQueue CPU quota. null = computed from gpu_capacity preset (small = 8 L4 × 32 vCPU + 4 RTX PRO 6000 × 48 vCPU = 448)."
  default     = null
}

variable "kueue_gpu_queue_memory" {
  type        = string
  description = "Override GPU ClusterQueue memory quota. null = computed from gpu_capacity preset (small = 8 L4 × 128 GiB + 4 RTX PRO 6000 × 192 GiB = 1792Gi)."
  default     = null
}

variable "kueue_gpu_queue_count" {
  type        = number
  description = "Override GPU ClusterQueue nvidia.com/gpu count quota. null = gpu_capacity preset (small = 8 L4 + 4 RTX PRO 6000 = 12). Must be ≤ the SUM of the GCE NVIDIA_L4_GPUS and NVIDIA_RTX_PRO_6000_GPUS regional quotas, or scale-up will block at the GCE layer."
  default     = null
}

variable "batch_pool_max_nodes_overrides" {
  type        = map(number)
  description = <<-EOT
    DEPRECATED — no-op since the Node Auto-Provisioning migration. Batch
    capacity is now governed by a cluster-wide envelope (batch_capacity in
    presets.tf, NAP resource_limits in terraform-infra/gke.tf). Override
    via var.kueue_batch_queue_cpu / var.kueue_batch_queue_memory instead.
    Variable kept for tfvars backwards-compatibility; will be removed in
    a future release.
  EOT
  default     = {}
}

variable "batch_zones" {
  type        = list(string)
  description = <<-EOT
    Zones the batch ComputeClass may create nodes in, e.g.
    ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"].
    Empty (default) = only the cluster's own zone.

    The cluster stays zonal — control plane, system/ui/platforma pools and
    their disks remain in the cluster zone. Only auto-created batch node
    pools spread, so a GCE stockout ("GCE out of resources") in one zone
    no longer blocks every batch job. All zones must be in var.region.
    Batch pods reach the zonal Filestore workspace from any zone in the
    region; that traffic is billed as inter-zone egress.

    Requires GKE >= 1.33.1-gke.1545000 (ComputeClass
    spec.priorityDefaults.location.zones).
  EOT
  default     = []

  validation {
    condition     = alltrue([for z in var.batch_zones : can(regex("^[a-z]+-[a-z]+[0-9]+-[a-z]$", z))])
    error_message = "batch_zones entries must be full zone names, e.g. \"us-central1-a\"."
  }
}

variable "kueue_provisioning_request_enabled" {
  type        = bool
  description = <<-EOT
    Gate batch admission on a ProvisioningRequest
    (best-effort-atomic-scale-up): Kueue admits a batch job only after the
    autoscaler has confirmed nodes for all of its pods. Prevents admitting
    jobs that fit the aggregate quota but no single node.

    Set false to admit on Kueue quota alone; pods then wait as Pending
    while the autoscaler scales up. Use when ProvisioningRequests misbehave
    on the cluster (e.g. repeated booking expiry during a stockout).
  EOT
  default     = true
}

variable "ui_pool_max_nodes" {
  type        = number
  description = "Match the infra module for symmetric tfvars; not used by this module directly."
  default     = null
}

variable "workspace_capacity_gb" {
  type        = number
  description = "Match the infra module for symmetric tfvars; not used by this module directly."
  default     = null
}

# -----------------------------------------------------------------------------
# Platforma application
# -----------------------------------------------------------------------------


variable "platforma_chart_version" {
  type        = string
  description = "Platforma chart version (empty = use chart default)."
  default     = ""
}

variable "helm_chart_repository" {
  type        = string
  description = "Override the source of the Platforma Helm chart with an OCI registry URL. Empty (default) uses the local chart bundled by install.sh at <module>/platforma."
  default     = ""
}

variable "platforma_image_override" {
  type        = string
  description = "Override Platforma container image (full repository:tag). Empty = use chart default."
  default     = ""
}

variable "deploy_platforma" {
  type        = bool
  description = "Deploy the Platforma application via Helm. Set to false to install only Kueue + AppWrapper — useful for testing the infra layer in isolation."
  default     = true
}

variable "admin_username" {
  type        = string
  description = "Default admin username for htpasswd auth (auto-generated path only)."
  default     = "platforma"
}

# -----------------------------------------------------------------------------
# Auth
# -----------------------------------------------------------------------------

variable "auth_method" {
  type        = string
  description = "DEPRECATED single-source selector, empty by default and selecting nothing when empty: 'htpasswd' (local), 'ldap' (corporate directory), or SSO via 'google', 'entra', or 'oidc'. Still honoured on its own, and rejected beside sso_provider, enable_local_users, sso_admin_users, ldap_admin_users or local_admin_users. Those combine; this does not."
  default     = ""

  validation {
    condition     = contains(["", "htpasswd", "ldap", "google", "entra", "oidc"], var.auth_method)
    error_message = "auth_method must be empty or one of: htpasswd, ldap, google, entra, oidc."
  }
}

# Secret values do not go through Terraform: install.sh keeps them in Secret
# Manager and creates the Kubernetes Secrets (see app.tf). These flags only say
# which optional Secrets exist.
variable "secrets_checksum" {
  type        = string
  description = "Checksum of the Secrets that the Backend reads (sha256 of their Secret Manager version numbers, computed by install.sh). A new value restarts the Backend pod. Empty = no annotation."
  default     = ""
}

variable "htpasswd_provided" {
  type        = bool
  description = "The Secret platforma-htpasswd-provided (key htpasswd) holds the htpasswd file of the local users."
  default     = false
}

variable "show_user_list" {
  type        = bool
  description = <<-EOT
    Show the list of users of the server to all users (used by the
    "pick a user" project-sharing affordance; other users type the
    recipient's login). true - all users can get the list; false - only
    administrators can get the list, so that on a multitenant instance users
    of one tenant cannot see users of other tenants.
  EOT
  default     = true
}

variable "ldap_server" {
  type        = string
  description = "LDAP server URL (e.g. ldaps://ldap.example.com:636)."
  default     = ""
}

variable "ldap_start_tls" {
  type        = bool
  description = "Enable StartTLS on the LDAP connection."
  default     = false
}

variable "ldap_bind_dn" {
  type        = string
  description = "Direct-bind DN template."
  default     = ""
}

variable "ldap_search_rules" {
  type        = list(string)
  description = "Search-bind rules."
  default     = []
}

variable "ldap_search_user" {
  type        = string
  description = "DN of the service account used to perform search queries."
  default     = ""
}

variable "ldap_search_password_set" {
  type        = bool
  description = "The Secret platforma-ldap-search-password (key password) holds the password of ldap_search_user."
  default     = false
}

# --- Google Workspace SSO (sso_provider=google) ---
# Issuer, scopes and prompt are predefined; operator supplies the client ID and secret.
variable "google_client_id" {
  type        = string
  description = "Google OAuth client ID (required when the SSO source is 'google')."
  default     = ""
}

# Google's token endpoint requires a client secret even for the PKCE flow.
variable "google_client_secret_set" {
  type        = bool
  description = "The Secret platforma-sso-client-secret (key client-secret) holds the Google OAuth client secret (required when the SSO source is 'google')."
  default     = false
}

# --- Microsoft Entra ID SSO (sso_provider=entra) ---
# Issuer is derived as https://login.microsoftonline.com/{tenant}/v2.0.
variable "entra_tenant_id" {
  type        = string
  description = "Entra directory (tenant) ID (required when the SSO source is 'entra')."
  default     = ""
}

variable "entra_client_id" {
  type        = string
  description = "Entra application (client) ID (required when the SSO source is 'entra')."
  default     = ""
}

# --- Custom OIDC SSO (sso_provider=oidc) ---
variable "oidc_issuer" {
  type        = string
  description = "OIDC issuer URL (required when the SSO source is 'oidc')."
  default     = ""

  validation {
    condition     = var.oidc_issuer == "" || can(regex("^https://\\S+$", var.oidc_issuer))
    error_message = "oidc_issuer must be a valid https:// URL."
  }
}

variable "oidc_client_id" {
  type        = string
  description = "Public OAuth client ID (required when the SSO source is 'oidc')."
  default     = ""
}

variable "oidc_scopes" {
  type        = string
  description = "Space-separated OIDC scopes (must contain 'openid'). Empty = backend default."
  default     = ""
}

variable "oidc_resource" {
  type        = string
  description = "Optional 'resource'/audience parameter (RFC 8707)."
  default     = ""
}

variable "oidc_prompt" {
  type        = string
  description = "Optional OIDC 'prompt' parameter (none|login|consent|select_account)."
  default     = ""
}

variable "oidc_user_id_claim" {
  type        = string
  description = "Optional JWT claim carrying the stable user id (backend default 'sub')."
  default     = ""
}

variable "oidc_groups_claim" {
  type        = string
  description = "Optional JWT claim carrying group memberships."
  default     = ""
}

variable "sso_provider" {
  type        = string
  description = "SSO source to advertise: 'none', 'google', 'entra' or 'oidc'. Combines with ldap_server and enable_local_users."
  default     = "none"

  validation {
    condition     = contains(["none", "google", "entra", "oidc"], var.sso_provider)
    error_message = "sso_provider must be one of: none, google, entra, oidc."
  }
}

variable "enable_local_users" {
  type        = bool
  description = "Advertise the users of the Secret platforma-htpasswd-provided as the 'local' login source. Requires htpasswd_provided."
  default     = false
}

variable "sso_admin_users" {
  type        = string
  description = "Semicolon-separated full-match regexps granting the admin role to logins from the SSO source, e.g. \"alice@example.com;^ops-.*$\"."
  default     = ""
}

variable "ldap_admin_users" {
  type        = string
  description = "Semicolon-separated full-match regexps granting the admin role to logins from the 'corp' LDAP source."
  default     = ""
}

variable "local_admin_users" {
  type        = string
  description = "Semicolon-separated full-match regexps granting the admin role to logins from the 'local' htpasswd source."
  default     = ""
}

# -----------------------------------------------------------------------------
# Data libraries
# -----------------------------------------------------------------------------

variable "enable_demo_data_library" {
  type        = bool
  description = "Mount MiLaboratories' public demo data library."
  default     = true
}

variable "data_libraries" {
  type = list(object({
    name              = string
    type              = string
    bucket            = string
    prefix            = optional(string, "")
    project_id        = optional(string, "")
    region            = optional(string, "")
    endpoint          = optional(string, "")
    external_endpoint = optional(string, "")
    # true: the Secret platforma-datasource-<name> (keys access-key,
    # secret-key) holds the S3 keys. install.sh creates it.
    has_credentials = optional(bool, false)
  }))
  default     = []
  description = "External read-only data libraries. The infra module grants GCS IAM for them; this one renders the chart's dataSources values. No keys here: an S3 entry with has_credentials reads them from a Secret."
}

# -----------------------------------------------------------------------------
# Extra Platforma server args
# -----------------------------------------------------------------------------

variable "additional_extra_args" {
  type        = list(string)
  description = "Additional command-line flags appended to the Platforma server's extraArgs, after the flags this module always sets (--default-docker-registry). Each element is one whole argument, e.g. \"--some-flag=value\"."
  default     = []

  validation {
    condition     = alltrue([for arg in var.additional_extra_args : startswith(arg, "-")])
    error_message = "Each element of additional_extra_args must be a single flag starting with '-' (e.g. \"--flag=value\"); do not split a flag and its value across elements unless the server expects them separately."
  }
}
