# =============================================================================
# Container image pull-through cache (quay.io mirror)
# =============================================================================
# Platforma block software images default to the prefix
# containers.pl-open.science/milaboratories/pl-containers, served from
# quay.io/milaboratories/pl-containers. This GAR remote repository proxies
# quay.io so the cluster pulls large images (e.g. the ~8GB python-rapids
# runenv) from a same-region cache instead of over the public internet on
# every job. The platforma module points the backend at it via
# --default-docker-registry (terraform-platforma/app.tf).
#
# GCP equivalent of the AWS ECR pull-through cache (aws/terraform/infra/storage.tf).
# GAR is fully managed: there is no proxy to deploy or operate, unlike a
# self-hosted Distribution/zot registry.
#
# The repo id is namespaced with resource_name_prefix so multiple Platforma
# deployments can share one project without colliding (same rationale as the
# service accounts and VPC).
# =============================================================================

resource "google_artifact_registry_repository" "pl_containers" {
  project       = var.project_id
  location      = var.region
  repository_id = "${var.resource_name_prefix}-containers"
  description   = "Pull-through cache mirror of quay.io for Platforma block software images"
  format        = "DOCKER"
  mode          = "REMOTE_REPOSITORY"

  remote_repository_config {
    description = "quay.io"
    docker_repository {
      custom_repository {
        uri = "https://quay.io"
      }
    }
  }

  cleanup_policies {
    id     = "expire-cached-after-90-days"
    action = "DELETE"
    condition {
      older_than = "7776000s" # 90 days, matches the AWS ECR cache lifecycle
    }
  }

  depends_on = [google_project_service.enabled]
}
