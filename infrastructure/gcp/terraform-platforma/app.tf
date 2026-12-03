# =============================================================================
# Platforma Helm release
# =============================================================================
# No secret value goes through Terraform: install.sh keeps the values in
# Secret Manager and creates the namespace and the Kubernetes Secrets with
# kubectl before this module is applied. This module only names them:
#   platforma-master-secret         master secret         (key master-secret)
#   platforma-license               license key           (key MI_LICENSE)
#   platforma-admin-htpasswd        admin login           (key htpasswd)
#   platforma-htpasswd-provided     local users           (key htpasswd)
#   platforma-ldap-search-password  LDAP search password  (key password)
#   platforma-sso-client-secret     Google client secret  (key client-secret)
#   platforma-datasource-<name>     S3 library keys       (access-key, secret-key)

# -----------------------------------------------------------------------------
# Data libraries — combine demo library (if enabled) with user-supplied list
# and render as Helm `dataSources` values. An S3 entry with has_credentials
# reads its keys from the Secret platforma-datasource-<name> (install.sh).
# -----------------------------------------------------------------------------
locals {
  # MiLaboratories' demo data library — same AWS S3 bucket the AWS CF stack
  # uses, mounted cross-cloud from GKE. Its read-only keys are public;
  # install.sh writes them to the Secret platforma-datasource-milabs-demo-data.
  demo_data_library = var.enable_demo_data_library ? [{
    name              = "milabs-demo-data"
    type              = "s3"
    bucket            = "milab-euce1-prod-eks-s3-farm-library"
    prefix            = ""
    project_id        = ""
    region            = "eu-central-1"
    endpoint          = ""
    external_endpoint = ""
    has_credentials   = true
  }] : []

  all_data_libraries = concat(var.data_libraries, local.demo_data_library)

  helm_data_sources = [
    for lib in local.all_data_libraries : merge(
      {
        name = lib.name
        type = lib.type
      },
      lib.type == "gcs" ? {
        gcs = merge(
          { bucket = lib.bucket },
          lib.prefix != "" ? { prefix = lib.prefix } : {},
          # projectId + serviceAccount are required by the Platforma binary for any
          # GCS data source. For same-project buckets the user can omit project_id
          # in their var.data_libraries entry — we default it to the cluster project
          # and use the server's Workload Identity SA. For cross-project public
          # buckets (like the demo library) the same defaults work because GCP
          # uses the SA only to sign requests; anonymous read still works.
          {
            projectId      = lib.project_id != "" ? lib.project_id : var.project_id
            serviceAccount = data.google_service_account.server.email
          },
        )
      } : {},
      lib.type == "s3" ? {
        s3 = merge(
          { bucket = lib.bucket },
          lib.prefix != "" ? { prefix = lib.prefix } : {},
          lib.region != "" ? { region = lib.region } : {},
          lib.endpoint != "" ? { endpoint = lib.endpoint } : {},
          lib.external_endpoint != "" ? { externalEndpoint = lib.external_endpoint } : {},
          lib.has_credentials ? {
            secretRef = {
              name           = "platforma-datasource-${lib.name}"
              accessKeyField = "access-key"
              secretKeyField = "secret-key"
            }
          } : {},
        )
      } : {},
    )
  ]

  # Image override → split repo:tag or just repo (let chart fill tag from appVersion)
  image_override_parts = var.platforma_image_override != "" ? split(":", var.platforma_image_override) : []

  # Block software images default to containers.pl-open.science/milaboratories/pl-containers
  # (served from quay.io). Rewrite that prefix to the per-install GAR pull-through cache the
  # infra module creates (terraform-infra/gar.tf), so the cluster pulls from a same-region
  # mirror. Mirrors the AWS ecr_registry local (aws/terraform/platforma/data.tf). The repo id
  # must match terraform-infra: ${resource_name_prefix}-containers.
  image_cache_registry    = "${var.region}-docker.pkg.dev/${var.project_id}/${var.resource_name_prefix}-containers"
  default_docker_registry = "${local.image_cache_registry}/milaboratories/pl-containers"

  auth_sources = {
    sso = (
      contains(["google", "entra", "oidc"], var.auth_method)
      ? var.auth_method
      : (var.sso_provider == "none" ? "" : var.sso_provider)
    )
    ldap  = var.ldap_server != "" && (var.auth_method == "" || var.auth_method == "ldap")
    local = var.enable_local_users || (var.auth_method == "htpasswd" && var.htpasswd_provided)
  }

  auth_combinable_variables_set = (
    var.sso_provider != "none"
    || var.enable_local_users
    || var.sso_admin_users != ""
    || var.ldap_admin_users != ""
    || var.local_admin_users != ""
  )

  _auth_admin_regexps = {
    for source, patterns in {
      sso   = var.sso_admin_users
      ldap  = var.ldap_admin_users
      local = var.local_admin_users
    } :
    source => [
      for pattern in split(";", patterns) : "admin=login=${trimspace(pattern)}"
      if trimspace(pattern) != ""
    ]
  }

  _auth_entry_google = merge({
    name = "google"
    type = "sso"
    sso = {
      issuer       = "https://accounts.google.com"
      clientId     = var.google_client_id
      scopes       = "openid profile email"
      prompt       = "consent"
      accessType   = "offline"
      clientSecret = { secretName = "platforma-sso-client-secret" }
    }
    map         = { login = "email", email = "email", displayName = "name" }
    lookUpAttr  = "email"
    createUsers = true
    },
    length(local._auth_admin_regexps.sso) > 0 ? { roles = { attrRegexps = local._auth_admin_regexps.sso } } : {},
  )

  _auth_entry_entra = merge({
    name = "entra"
    type = "sso"
    sso = {
      issuer      = "https://login.microsoftonline.com/${var.entra_tenant_id}/v2.0"
      clientId    = var.entra_client_id
      userIdClaim = "oid"
    }
    trustUnverifiedEmail = true
    map                  = { login = "preferred_username", email = "email", displayName = "name", groups = "groups" }
    lookUpAttr           = "email"
    createUsers          = true
    },
    length(local._auth_admin_regexps.sso) > 0 ? { roles = { attrRegexps = local._auth_admin_regexps.sso } } : {},
  )

  _auth_entry_oidc = merge({
    name = "oidc"
    type = "sso"
    sso = {
      issuer      = var.oidc_issuer
      clientId    = var.oidc_client_id
      scopes      = var.oidc_scopes
      resource    = var.oidc_resource
      prompt      = var.oidc_prompt
      userIdClaim = var.oidc_user_id_claim
    }
    map         = { email = "email", displayName = "name", groups = var.oidc_groups_claim }
    lookUpAttr  = "email"
    createUsers = true
    },
    length(local._auth_admin_regexps.sso) > 0 ? { roles = { attrRegexps = local._auth_admin_regexps.sso } } : {},
  )

  _auth_entry_corp = merge({
    name = "corp"
    type = "ldap"
    ldap = merge({
      url         = var.ldap_server
      startTLS    = var.ldap_start_tls
      userDN      = var.ldap_bind_dn
      bindDN      = var.ldap_search_user
      searchRules = var.ldap_search_rules
      },
      var.ldap_search_password_set ? {
        bindPasswordSecretRef = {
          name = "platforma-ldap-search-password"
          key  = "password"
        }
      } : {},
    )
    createUsers = true
    },
    var.ldap_search_user != "" ? { map = { email = "mail", displayName = "displayName" } } : {},
    length(local._auth_admin_regexps.ldap) > 0 ? { roles = { attrRegexps = local._auth_admin_regexps.ldap } } : {},
  )

  _auth_entry_local = merge({
    name = "local"
    type = "htpasswd"
    htpasswd = {
      secretName = "platforma-htpasswd-provided"
      secretKey  = "htpasswd"
    }
    },
    length(local._auth_admin_regexps.local) > 0 ? { roles = { attrRegexps = local._auth_admin_regexps.local } } : {},
  )

  # The admin password is in Secret Manager (<cluster_name>-admin-password);
  # install.sh writes its htpasswd line to the Secret platforma-admin-htpasswd.
  _auth_entry_admin = {
    name  = "admin"
    type  = "htpasswd"
    title = "Administrator"
    htpasswd = {
      secretName = "platforma-admin-htpasswd"
      secretKey  = "htpasswd"
    }
    adminUsers = [var.admin_username]
  }

  admin_password_secret_id = "${var.cluster_name}-admin-password"

  auth_providers = concat(
    local.auth_sources.sso == "google" ? [local._auth_entry_google] : [],
    local.auth_sources.sso == "entra" ? [local._auth_entry_entra] : [],
    local.auth_sources.sso == "oidc" ? [local._auth_entry_oidc] : [],
    local.auth_sources.ldap ? [local._auth_entry_corp] : [],
    local.auth_sources.local ? [local._auth_entry_local] : [],
    [local._auth_entry_admin],
  )
}

# Storage class for the database disk. It is the same as the GKE
# "premium-rwo" class (pd-ssd), but with reclaim policy Retain: when the
# database PVC or the namespace is deleted, the disk stays. The database is
# customer data, and teardown.sh keeps it by default. The storage class of an
# existing PVC cannot change, so the chart keeps the class of a PVC that
# already exists (an install from an older version keeps "premium-rwo";
# teardown.sh sets Retain on its PV).
resource "kubernetes_storage_class" "database_retain" {
  metadata {
    name = "platforma-database-retain"
  }
  storage_provisioner    = "pd.csi.storage.gke.io"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type = "pd-ssd"
    # Labels on the disk. GKE removes its own goog-k8s-* labels when the
    # cluster is deleted; teardown.sh and install.sh find a kept database
    # disk by these labels. Must match DB_DISK_LABELS in teardown.sh.
    labels = "platforma-installation=${var.cluster_name},platforma-component=database"
  }
}

# Platforma Helm release. Gated on var.deploy_platforma so users can stand up
# infrastructure + cluster controllers (Kueue, AppWrapper) for testing without
# the application — useful for isolating infra issues from app issues.
resource "helm_release" "platforma" {
  count = var.deploy_platforma ? 1 : 0

  name = var.helm_release_name
  # Chart source: local path by default (the chart that ships with this
  # repo). When helm_chart_repository is set, pull from that OCI registry
  # instead — typical use is the GAR helm repo provisioned in
  # helm_registry.tf for fast iteration on chart changes during a GCP
  # deployment.
  repository = var.helm_chart_repository != "" ? var.helm_chart_repository : null
  chart      = var.helm_chart_repository != "" ? "platforma" : "${path.module}/../../../charts/platforma"
  version    = var.helm_chart_repository != "" && var.platforma_chart_version != "" ? var.platforma_chart_version : null
  # The namespace is created by install.sh (with the Secrets in it).
  namespace = var.platforma_namespace

  # Cluster-specific values computed from Terraform state.
  values = [
    yamlencode(merge(
      length(local.image_override_parts) > 0 ? {
        image = merge(
          { repository = local.image_override_parts[0] },
          length(local.image_override_parts) > 1 ? { tag = local.image_override_parts[1] } : {},
        )
      } : {},
      { dataSources = local.helm_data_sources },
      {
        environment = "gcp"

        storage = {
          database = {
            size         = "50Gi"
            storageClass = kubernetes_storage_class.database_retain.metadata[0].name
          }
          workspace = {
            filestore = {
              enabled      = true
              instanceName = data.google_filestore_instance.workspace.name
              location     = data.google_filestore_instance.workspace.location
              shareName    = data.google_filestore_instance.workspace.file_shares[0].name
              ip           = data.google_filestore_instance.workspace.networks[0].ip_addresses[0]
              path         = "/"
            }
          }
          main = {
            type = "gcs"
            gcs = {
              bucket         = data.google_storage_bucket.primary.name
              projectId      = var.project_id
              serviceAccount = data.google_service_account.server.email
            }
          }
        }

        auth = {
          showUserListTo = var.show_user_list ? "users" : "admins"
          providers      = local.auth_providers
        }

        masterSecret = {
          secretName = "platforma-master-secret"
          secretKey  = "master-secret"
        }

        license = {
          secretName = "platforma-license"
          secretKey  = "MI_LICENSE"
        }

        serviceAccount = {
          create = true
          annotations = {
            "iam.gke.io/gcp-service-account" = data.google_service_account.server.email
          }
        }

        # Job pods get no Google identity: no Workload Identity annotation.
        # The backend moves all data; jobs use only the workspace.
        jobServiceAccount = {
          create      = true
          annotations = {}
        }

        # Chart's built-in ingress disabled — we provision a GKE Gateway + HTTPRoute
        # externally in dns_tls.tf when var.ingress_enabled = true.
        ingress = {
          enabled = false
        }

        kueue = {
          mode = "dedicated"
          # gpuCpu/gpuRam/gpuMemory are added only when GPU is enabled — the
          # chart requires them if kueue.pools.gpu.enabled, and they mirror the
          # largest GPU node provisioned (see effective_gpu_max_job_* in
          # presets.tf; install.sh derives them from the discovered pools).
          maxJobResources = merge({
            cpu    = local.effective_kueue_max_job_cpu
            memory = local.effective_kueue_max_job_memory
            }, var.enable_gpu ? {
            gpuCpu    = local.effective_gpu_max_job_cpu
            gpuRam    = local.effective_gpu_max_job_ram
            gpuMemory = local.effective_gpu_max_job_memory
          } : {})
          provisioningRequest = {
            enabled = var.kueue_provisioning_request_enabled
          }
          pools = {
            ui = {
              nodeSelector = {
                role = "ui"
              }
              tolerations = [{
                key    = "dedicated"
                value  = "ui"
                effect = "NoSchedule"
              }]
            }
            batch = {
              # Batch pods select the custom ComputeClass (computeclass.tf),
              # which provisions n2d/n2 standard and highmem nodes on demand
              # (16 vCPU up to 96, n2d first and n2 as the stockout fallback). This nodeSelector
              # both ATTRACTS batch pods to ComputeClass nodes and triggers
              # the class's node-pool auto-creation. The taint set on the
              # class nodes plus this toleration isolates batch work from
              # system/ui pods.
              nodeSelector = {
                "cloud.google.com/compute-class" = "platforma-batch"
              }
              tolerations = [{
                key    = "dedicated"
                value  = "batch"
                effect = "NoSchedule"
              }]
            }
            # GPU pool not provisioned by the GCP module (no GPU node pool in
            # gke.tf). Disable so the chart skips the nvidia-device-plugin
            # DaemonSet, GPU ResourceFlavor + ClusterQueue, and the
            # --runner-gpu-available=enabled flag. Add a GPU pool to gke.tf
            # before flipping this back on — and set maxJobResources.gpuMemory
            # to the largest VRAM available on a single GPU node (chart fails
            # to render otherwise).
            gpu = {
              enabled = var.enable_gpu
              tolerations = [{
                key      = "nvidia.com/gpu"
                operator = "Equal"
                value    = "present"
                effect   = "NoSchedule"
              }]
            }
          }
          dedicated = {
            resources = {
              ui = {
                cpu    = 16
                memory = "64Gi"
              }
              batch = {
                cpu    = local.effective_kueue_batch_queue_cpu
                memory = local.effective_kueue_batch_queue_memory
              }
              # GPU ClusterQueue admission cap. Sized from gpu_capacity in
              # presets.tf so the GCE NVIDIA_L4_GPUS regional quota is the
              # binding constraint (not Kueue admission). The "gpu" field
              # name maps to "nvidia.com/gpu" inside the chart template
              # (helm/charts/platforma/templates/kueue-clusterqueues.yaml).
              gpu = {
                cpu    = local.effective_kueue_gpu_queue_cpu
                memory = local.effective_kueue_gpu_queue_memory
                gpu    = local.effective_kueue_gpu_queue_count
              }
            }
          }
        }

        app = {
          # Restarts the Backend pod when a Secret it reads changes (it reads
          # them as environment variables at start). install.sh computes the
          # value from Secret Manager version numbers, not from the values.
          podAnnotations = var.secrets_checksum != "" ? { "platforma.bio/secrets-checksum" = var.secrets_checksum } : {}

          # Resource sizing mirrors AWS CloudFormation (cloudformation-eks-1-35.yaml
          # platforma-values.yaml block): 4 CPU / 16 GiB requested, 8 CPU / 32 GiB
          # limit. CPU limit > request lets platforma burst on bursty workflow
          # scheduling; memory limit > request gives burst headroom before the
          # kernel OOM-kills under spikes.
          #
          # The backend runs on its own dedicated node pool (role=platforma,
          # tainted dedicated=platforma), split out from the system pool so its
          # memory can grow into a whole node without contending with the cluster
          # services. The default platforma_pool_machine_type is
          # n2d-standard-16 (~58 GiB allocatable), which realizes the full 32 GiB
          # limit below with headroom.
          resources = {
            requests = {
              cpu    = 4
              memory = "16Gi"
            }
            limits = {
              cpu    = 8
              memory = "32Gi"
            }
          }
          # No zone constraint is needed here: the platforma node pool is defined
          # in terraform-infra/gke.tf with location = local.zone, and the cluster
          # is zonal (main.tf: zone = "${region}-${zone_suffix}"). Every node pool
          # — and the zonal database PD — lives in that single zone, so there is no
          # cross-AZ attach risk to pin against (unlike AWS EKS, whose pools can
          # span AZs). role=platforma + the taint toleration are all that's needed.
          nodeSelector = {
            role = "platforma"
          }
          tolerations = [{
            key    = "dedicated"
            value  = "platforma"
            effect = "NoSchedule"
          }]
          # Inherit chart defaults: app.debug.enabled = false (production log
          # level, debug API still bound to localhost via chart default) and
          # app.logging.persistence.enabled = true (20Gi PVC with rotation,
          # mirrors the EBS log volume on the AWS CloudFormation path).
          #
          # Tell the GKE Gateway controller to forward to the gRPC port over
          # HTTP/2 cleartext. Without this the controller defaults to HTTP/1.1
          # and the gRPC backend rejects, marking it unhealthy. Replaces the
          # parallel platforma-grpc Service we used to provision in
          # dns_tls.tf — chart-side knob is the supported path now that
          # values.yaml exposes app.serviceAppProtocols.
          serviceAppProtocols = {
            grpc = "kubernetes.io/h2c"
          }

          # Pull block software images through the GAR quay.io mirror (the infra
          # module's pull-through cache) instead of from quay.io directly. Kubelet
          # pulls with the node service account, so no registry login is necessary.
          extraArgs = concat(
            [
              "--default-docker-registry=${local.default_docker_registry}",
            ],
            var.additional_extra_args,
          )
        }
      }
    ))
  ]

  # Apply on both install/upgrade and uninstall. Bumped from 600 (10 min)
  # because uninstall can stretch when DaemonSet pods (e.g.
  # nvidia-device-plugin) finish their preStop hooks slowly and PVCs unbind —
  # 10 min was hit in IM destroys, leaving the helm release stuck and
  # downstream certmap deletion racing the gateway-controller cleanup.
  timeout = 1800

  # Cross-module dependencies (Filestore, Workload Identity bindings, GCS
  # IAM) are guaranteed by install.sh applying the infra module first.
  depends_on = [
    helm_release.kueue,
    kubectl_manifest.appwrapper_namespace,
    kubectl_manifest.appwrapper,
    kubectl_manifest.appwrapper_deployment,
  ]

  lifecycle {
    precondition {
      condition     = var.auth_method == "" || !local.auth_combinable_variables_set
      error_message = <<-EOT
        auth_method is deprecated and cannot be combined with the login-source variables.
        auth_method = "${var.auth_method}" is set beside at least one of sso_provider,
        enable_local_users, sso_admin_users, ldap_admin_users or local_admin_users.
        Leave auth_method unset and express the same configuration with the variables that combine:
          auth_method = "google" / "entra" / "oidc"  ->  sso_provider = that value
          auth_method = "ldap"                       ->  ldap_server already switches the source on
          auth_method = "htpasswd" + htpasswd_provided ->  enable_local_users = true
      EOT
    }
    precondition {
      condition     = length([for arg in var.additional_extra_args : arg if startswith(arg, "--admin-user")]) == 0
      error_message = <<-EOT
        additional_extra_args still carries a --admin-user flag, which this module no longer honours.
        Under auth.providers the backend grants the admin role per login source, so a global
        --admin-user reaches nobody and no layer warns you.
        Move each pattern to the variable of the source that authenticates it:
          the SSO source   ->  sso_admin_users
          the corp LDAP    ->  ldap_admin_users
          the local users  ->  local_admin_users
        Each takes semicolon-separated full-match regexps, e.g. "alice@example.com;^ops-.*$".
      EOT
    }
    precondition {
      condition     = !var.enable_local_users || var.htpasswd_provided
      error_message = "enable_local_users is true but htpasswd_provided is false. The 'local' source advertises the Secret platforma-htpasswd-provided, so create it (install.sh does) and set htpasswd_provided, or leave enable_local_users false and use the admin login."
    }
    precondition {
      condition     = !var.htpasswd_provided || var.enable_local_users || var.auth_method != ""
      error_message = <<-EOT
        htpasswd_provided is set but no login source advertises it. auth_method is empty and
        enable_local_users is false, so those users would have no login at all after this apply.
        Add:
          enable_local_users = true
        Earlier versions advertised the file whenever auth_method held its old "htpasswd" default.
        That default is gone, so the source is now named rather than implied.
      EOT
    }
    precondition {
      condition = alltrue([
        var.sso_admin_users == "" || local.auth_sources.sso != "",
        var.ldap_admin_users == "" || local.auth_sources.ldap,
        var.local_admin_users == "" || local.auth_sources.local,
      ])
      error_message = <<-EOT
        An admin-user variable names patterns for a login source this apply does not advertise.
        The patterns are computed and dropped, so they grant the admin role to nobody and no
        layer warns you.
        Advertise the source, or clear the patterns:
          sso_admin_users    ->  sso_provider = "google" / "entra" / "oidc"
          ldap_admin_users   ->  ldap_server = the directory URL
          local_admin_users  ->  enable_local_users = true
      EOT
    }
    precondition {
      condition     = local.auth_sources.sso != "google" || var.google_client_id != ""
      error_message = "google_client_id is required when the SSO source is 'google'."
    }
    precondition {
      condition     = local.auth_sources.sso != "google" || var.google_client_secret_set
      error_message = "The Google client secret is required when the SSO source is 'google': create the Secret platforma-sso-client-secret (install.sh does) and set google_client_secret_set."
    }
    precondition {
      condition     = local.auth_sources.sso != "entra" || (var.entra_tenant_id != "" && var.entra_client_id != "")
      error_message = "entra_tenant_id and entra_client_id are both required when the SSO source is 'entra'."
    }
    precondition {
      condition     = local.auth_sources.sso != "oidc" || (var.oidc_issuer != "" && var.oidc_client_id != "")
      error_message = "oidc_issuer and oidc_client_id are both required when the SSO source is 'oidc'."
    }
  }
}
