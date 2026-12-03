# Proves batch_zones reaches the batch ComputeClass only when set, is
# rejected outside var.region, and that kueue_provisioning_request_enabled
# reaches the chart's kueue.provisioningRequest.enabled.

mock_provider "google" {}
mock_provider "google-beta" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "http" {}
mock_provider "random" {}

variables {
  project_id              = "test-project"
  gcs_bucket              = "test-bucket"
  filestore_instance_name = "test-filestore"
  region                  = "us-central1"
  # sha256 of the mocked install.yaml below
  appwrapper_install_yaml_sha256 = "506145b98912425cdf160998240592f9ded082513bad6bcdbe911ff2ecdc876b"
}

override_data {
  target = data.http.appwrapper_manifest
  values = {
    # Holds the image, the resources block and the config and annotation
    # anchors once each, so helm.tf's integrity postconditions pass without the
    # real release download.
    response_body = "      leaderElection: true\n        kubectl.kubernetes.io/default-container: manager\nimage: quay.io/milaboratories/pl-containers:appwrapper-v1.2.3-milab.1\n        resources:\n          limits:\n            cpu: \"2\"\n            memory: 128Mi\n          requests:\n            cpu: 100m\n            memory: 64Mi\n"
  }
}

override_data {
  target = data.kubectl_file_documents.appwrapper
  values = {
    documents = []
    manifests = {
      "/api/v1/namespaces/appwrapper-system"                                                 = "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: appwrapper-system\n"
      "/apis/apps/v1/namespaces/appwrapper-system/deployments/appwrapper-controller-manager" = "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: appwrapper-controller-manager\n  namespace: appwrapper-system\n"
    }
  }
}

override_data {
  target = data.google_filestore_instance.workspace
  values = {
    file_shares = [{
      name               = "share"
      capacity_gb        = 1024
      nfs_export_options = []
      source_backup      = ""
    }]
    networks = [{
      ip_addresses      = ["10.0.0.2"]
      connect_mode      = "DIRECT_PEERING"
      modes             = ["MODE_IPV4"]
      network           = "default"
      reserved_ip_range = ""
    }]
  }
}


run "batch_zones_default_keeps_cluster_zone_only" {
  # apply against the mock providers: the chart values are unknown at plan.
  command = apply

  assert {
    condition     = !contains(keys(yamldecode(kubectl_manifest.batch_compute_class.yaml_body).spec), "priorityDefaults")
    error_message = "empty batch_zones must not set spec.priorityDefaults"
  }

  assert {
    condition     = yamldecode(nonsensitive(helm_release.platforma[0].values[0])).kueue.provisioningRequest.enabled == true
    error_message = "ProvisioningRequest admission must stay on by default"
  }
}

run "batch_zones_set_spreads_compute_class" {
  # apply against the mock providers: the chart values are unknown at plan.
  command = apply

  variables {
    batch_zones                        = ["us-central1-a", "us-central1-b", "us-central1-f"]
    kueue_provisioning_request_enabled = false
  }

  assert {
    condition     = yamldecode(kubectl_manifest.batch_compute_class.yaml_body).spec.priorityDefaults.location.zones == ["us-central1-a", "us-central1-b", "us-central1-f"]
    error_message = "batch_zones must land in spec.priorityDefaults.location.zones"
  }

  assert {
    condition     = length(yamldecode(kubectl_manifest.batch_compute_class.yaml_body).spec.priorities) > 0
    error_message = "priorities must still be rendered next to priorityDefaults"
  }

  assert {
    condition     = yamldecode(nonsensitive(helm_release.platforma[0].values[0])).kueue.provisioningRequest.enabled == false
    error_message = "kueue_provisioning_request_enabled = false must reach the chart"
  }
}

run "batch_zones_outside_region_rejected" {
  command = plan

  variables {
    batch_zones = ["us-central1-a", "europe-west1-b"]
  }

  expect_failures = [
    kubectl_manifest.batch_compute_class,
  ]
}

run "batch_zones_malformed_rejected" {
  command = plan

  variables {
    batch_zones = ["us-central1"]
  }

  expect_failures = [
    var.batch_zones,
  ]
}
