# =============================================================================
# Service accounts + Workload Identity bindings
# =============================================================================
# One GCP service account, for the Platforma server pod:
#   <prefix>-server — reads secrets, reads and writes the primary GCS bucket,
#                     signs download URLs.
# It is bound via Workload Identity to the server K8s SA of the Helm chart
# (with release name "platforma": "platforma").
#
# The jobs get no Google service account and no Google Cloud permission. The
# backend moves all data between the workspace, the primary bucket and the
# data libraries; job pods read and write only the workspace. The chart still
# creates the jobs K8s SA ("platforma-jobs"), without an annotation.
# =============================================================================

locals {
  k8s_namespace = var.platforma_namespace
  # The chart's `platforma.fullname` helper: if release name contains chart name ("platforma"),
  # use release name directly. With release="platforma", server SA = "platforma".
  k8s_sa_server = var.helm_release_name
}

resource "google_service_account" "server" {
  account_id   = "${var.resource_name_prefix}-server"
  display_name = "Platforma server (Workload Identity for K8s SA ${local.k8s_sa_server})"
  project      = var.project_id

  depends_on = [google_project_service.enabled]
}

# Primary GCS bucket access — server reads/writes project state + results.
resource "google_storage_bucket_iam_member" "server_bucket_admin" {
  bucket = google_storage_bucket.primary.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.server.email}"
}

# Auto-grant the server SA read access to same-project GCS data library
# buckets. The user lists buckets in var.data_libraries; for any GCS entry
# whose project_id is empty (defaults to this project) or matches var.project_id,
# we grant roles/storage.objectViewer to the server SA (the backend reads and
# imports the library data; jobs do not read buckets).
#
# Cross-project entries (project_id set to a different project) are skipped —
# the deployer SA can't touch IAM on a foreign project without extra setup, so
# the user must pre-grant manually. S3 entries are skipped (auth via HMAC keys).
#
# Without this, fresh installs of same-project data libraries silently fail
# at pod-init time with "AccessDenied" listing the bucket — discovered only
# when the pod can't initialise its data sources.
locals {
  same_project_gcs_libraries = {
    for lib in var.data_libraries : lib.name => lib
    if lib.type == "gcs" && (lib.project_id == "" || lib.project_id == var.project_id)
  }
}

resource "google_storage_bucket_iam_member" "data_library_server_objectviewer" {
  for_each = local.same_project_gcs_libraries

  bucket = each.value.bucket
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.server.email}"
}

# Workload Identity: bind GCP SA -> K8s SA.
# This grants the K8s SA permission to impersonate the GCP SA.
#
# depends_on the cluster: the WI Identity Pool (<project>.svc.id.goog)
# is created lazily by GKE after the cluster comes up. Without this
# explicit dep, Terraform parallelises resource creation and can submit
# the IAM binding before the pool exists, producing:
#   Error 400: Identity Pool does not exist
# Adding the cluster dep forces TF to serialise: cluster first, then
# bindings.
resource "google_service_account_iam_member" "server_wi" {
  service_account_id = google_service_account.server.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${local.k8s_namespace}/${local.k8s_sa_server}]"

  depends_on = [google_container_cluster.primary]
}

# Self-impersonation for signBlob: Platforma server presigns GCS URLs for the
# Desktop App to download results. Signing blobs requires `iam.serviceAccounts.signBlob`,
# which Workload Identity does NOT grant by default. Granting the server SA the
# Token Creator role on itself unlocks self-signing.
resource "google_service_account_iam_member" "server_token_creator_self" {
  service_account_id = google_service_account.server.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.server.email}"
}

