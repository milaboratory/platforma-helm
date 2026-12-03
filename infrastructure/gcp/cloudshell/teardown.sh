#!/usr/bin/env bash
# =============================================================================
# Platforma on GCP — Infrastructure Manager teardown
# =============================================================================
# Cleans up an IM deployment created by install.sh.
#
# By default the teardown KEEPS the customer data:
#   - the primary GCS bucket and its objects,
#   - the Filestore workspace instance (and the VPC network, the private
#     service access range and the peering that the instance needs),
#   - the database persistent disk.
# Everything else is deleted. At the end, the script shows the names of the
# kept resources and the commands that delete them.
#
# To delete the data too, set DELETE_ALL_DATA=true or give the flag
# --delete-all-data. Then the script deletes everything, as before.
#
# Steps:
#   1. Scale Platforma to 0. Set reclaim policy Retain on the database PV
#      (Delete when you delete all data). Delete the chart's PVCs (workspace,
#      database, logs). The PVCs have helm.sh/resource-policy=keep, so helm
#      uninstall leaves them; while they are bound, terraform waits ~30 min
#      on kubernetes.io/pv-protection finalizers.
#   2. Delete the platforma IM deployment.
#   3. Keep the data: remove the kept resources from the Terraform state of
#      the infra IM deployment (lock, export state, edit, import, unlock).
#      Delete all data: empty the primary bucket.
#   4. Delete the infra IM deployment.
#
# Run this script instead of a raw 'gcloud infra-manager deployments delete'.
#
# Inputs (same env vars install.sh uses; missing values prompt or auto-detect):
#   PROJECT_ID          GCP project (defaults to gcloud config)
#   DEPLOYMENT_NAME     IM deployment name           (default: platforma)
#   IM_LOCATION         IM deployment region         (default: europe-west1)
#   CLUSTER_NAME        GKE cluster name             (default: ${DEPLOYMENT_NAME}-cluster)
#   PLATFORMA_NAMESPACE Namespace holding chart PVCs (default: platforma)
#   DELETE_ALL_DATA     true = also delete the bucket, Filestore, the database
#                       disk and the VPC network (default: false = keep them).
#                       The flag --delete-all-data does the same.
#   SKIP_PERMISSION_CHECK true = skip the Infrastructure Manager permission
#                       pre-check of the keep mode (default: false)
# =============================================================================

set -euo pipefail

# Silently lowercase identifier-style inputs — see install.sh for rationale.
# GKE cluster names, Kubernetes namespaces, project IDs, IM deployment names
# and regions are lowercase-only; case-sensitive inputs are left untouched.
for _lc_var in PROJECT_ID DEPLOYMENT_NAME IM_LOCATION CLUSTER_NAME PLATFORMA_NAMESPACE; do
  _lc_val="${!_lc_var:-}"
  [[ -n "${_lc_val}" ]] && printf -v "${_lc_var}" '%s' "${_lc_val,,}"
done
unset _lc_var _lc_val

bold()  { printf '\033[1m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*" >&2; }
info()  { printf '  \033[36m→\033[0m %s\n' "$*"; }
warn()  { printf '  \033[33m!\033[0m %s\n' "$*"; }

require_command() {
  command -v "$1" >/dev/null 2>&1 || { red "Required command '$1' not found in PATH."; exit 1; }
}

# Strong-confirmation prompt for destructive actions. Operator must type the
# expected phrase verbatim (case-sensitive) to proceed — same UX pattern as
# GitHub's "type the repo name to delete" confirm box. Empty input or any
# mismatch aborts. Exits 0 (clean abort) rather than 1 because the operator
# intentionally backed out, not an error condition.
require_phrase() {
  local expected="$1"
  echo
  bold "Confirm destructive action"
  red   "  This will permanently delete the deployment and its data."
  echo  "  Type exactly the following to proceed (or anything else to abort):"
  echo  "    ${expected}"
  echo
  local input
  read -r -p "  Confirmation: " input
  if [[ "${input}" != "${expected}" ]]; then
    red "  Phrase did not match — aborting."
    exit 0
  fi
  echo
}

# Selects the mode from DELETE_ALL_DATA or the --delete-all-data flag.
# Default: keep the customer data.
DELETE_DATA=false
resolve_delete_mode() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --delete-all-data) DELETE_ALL_DATA=true ;;
      -h|--help)
        echo "Usage: bash $0 [--delete-all-data]"
        echo "  Default: keep the bucket, Filestore (with its VPC network) and the database disk."
        echo "  --delete-all-data (or DELETE_ALL_DATA=true): delete them too."
        exit 0
        ;;
      *) red "Unknown argument: ${arg}. Usage: bash $0 [--delete-all-data]"; exit 1 ;;
    esac
  done
  case "${DELETE_ALL_DATA:-false}" in
    true)  DELETE_DATA=true ;;
    false) DELETE_DATA=false ;;
    *) red "DELETE_ALL_DATA='${DELETE_ALL_DATA}' is invalid: use true or false."; exit 1 ;;
  esac
}

# -----------------------------------------------------------------------------
# HTTP calls with retry
# -----------------------------------------------------------------------------
# http_retry <what> <curl arguments…>
# Runs curl and writes the response body to stdout. Retries on HTTP 429, on
# 5xx and on a failed connection, with exponential backoff (2, 4, 8, 16 s;
# a Retry-After header in seconds, up to 60, is used instead). Other errors,
# and the last failed attempt, return 1 with the status and the body on
# stderr. <what> names the call in messages; the curl arguments are not
# printed, because they contain the access token.
HTTP_RETRY_ATTEMPTS="${HTTP_RETRY_ATTEMPTS:-5}"
http_retry() {
  local what="$1"; shift
  local attempt=1 delay=2 code wait hdr body
  hdr="$(mktemp)"; body="$(mktemp)"
  while :; do
    code="$(curl -sS -o "${body}" -D "${hdr}" -w '%{http_code}' "$@" 2>/dev/null || true)"
    [[ -z "${code}" ]] && code=000
    case "${code}" in
      2??)
        cat "${body}"
        rm -f "${hdr}" "${body}"
        return 0
        ;;
      429|5??|000)
        if (( attempt >= HTTP_RETRY_ATTEMPTS )); then
          red "${what}: HTTP ${code} after ${attempt} attempts."
          sed 's/^/    /' "${body}" >&2
          rm -f "${hdr}" "${body}"
          return 1
        fi
        wait="$(sed -n 's/^[Rr]etry-[Aa]fter: *\([0-9][0-9]*\).*/\1/p' "${hdr}" | head -1)"
        if [[ -z "${wait}" ]]; then
          wait="${delay}"
        elif (( wait > 60 )); then
          wait=60
        fi
        # stderr: stdout is the response body.
        warn "${what}: HTTP ${code}; retry ${attempt}/$(( HTTP_RETRY_ATTEMPTS - 1 )) in ${wait}s…" >&2
        sleep "${wait}"
        delay=$(( delay * 2 ))
        attempt=$(( attempt + 1 ))
        ;;
      *)
        red "${what}: HTTP ${code}."
        sed 's/^/    /' "${body}" >&2
        rm -f "${hdr}" "${body}"
        return 1
        ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Permission pre-check for the keep mode
# -----------------------------------------------------------------------------
# To keep the data, the script edits the Terraform state of the infra IM
# deployment. That needs more than the delete:
#   gcloud infra-manager deployments lock              config.deployments.lock
#   gcloud infra-manager deployments export-lock       config.deployments.getLock
#   gcloud infra-manager deployments export-statefile  config.deployments.getState
#   gcloud infra-manager deployments import-statefile  config.deployments.updateState
#   gcloud infra-manager deployments unlock            config.deployments.unlock
# roles/config.admin has all of them. The check runs before anything is
# changed, so a missing permission does not stop a half-done teardown. It asks
# the deployment itself (testIamPermissions), so grants on the project and on
# the deployment both count.
KEEP_MODE_PERMISSIONS=(
  config.deployments.lock
  config.deployments.getLock
  config.deployments.getState
  config.deployments.updateState
  config.deployments.unlock
)
check_keep_permissions() {
  local deployment_name="$1"
  bold "Checking the Infrastructure Manager permissions for the keep mode"

  if ! gcloud infra-manager deployments describe "${deployment_name}" \
       --location="${IM_LOCATION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    info "IM deployment ${deployment_name} not found or not readable. Skipping the check."
    echo
    return 0
  fi

  local body response granted missing=() perm
  body="$(printf '%s\n' "${KEEP_MODE_PERMISSIONS[@]}" | jq -R . | jq -s '{permissions: .}')"
  if ! response="$(http_retry "Infrastructure Manager testIamPermissions" -X POST \
        -H "Authorization: Bearer $(gcloud auth print-access-token)" \
        -H "Content-Type: application/json" \
        -d "${body}" \
        "https://config.googleapis.com/v1/projects/${PROJECT_ID}/locations/${IM_LOCATION}/deployments/${deployment_name}:testIamPermissions")"; then
    red "Could not check the permissions on ${deployment_name}."
    red "  → Nothing was changed. Fix the error above, or skip the check with"
    red "    SKIP_PERMISSION_CHECK=true if you are sure that you have roles/config.admin."
    exit 1
  fi
  granted="$(jq -r '.permissions[]?' <<<"${response}")"
  for perm in "${KEEP_MODE_PERMISSIONS[@]}"; do
    grep -qxF "${perm}" <<<"${granted}" || missing+=("${perm}")
  done

  # The kept database disk gets labels (label_database_disk).
  local project_response
  if project_response="$(http_retry "Resource Manager testIamPermissions" -X POST \
        -H "Authorization: Bearer $(gcloud auth print-access-token)" \
        -H "Content-Type: application/json" \
        -d '{"permissions":["compute.disks.setLabels"]}' \
        "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:testIamPermissions")"; then
    jq -e '.permissions // [] | index("compute.disks.setLabels")' <<<"${project_response}" >/dev/null \
      || missing+=("compute.disks.setLabels (project; for example roles/compute.storageAdmin)")
  else
    red "Could not check compute.disks.setLabels on project ${PROJECT_ID}."
    red "  → Nothing was changed. Fix the error above, or skip the check with SKIP_PERMISSION_CHECK=true."
    exit 1
  fi

  if (( ${#missing[@]} > 0 )); then
    red "To keep the data, you need these permissions on ${deployment_name}:"
    for perm in "${missing[@]}"; do red "    ${perm}   (missing)"; done
    red "  The config.deployments.* permissions are in roles/config.admin (Infra Manager Admin)."
    red "  → Nothing was changed. Grant the role and re-run:"
    red "      gcloud projects add-iam-policy-binding ${PROJECT_ID} \\"
    red "        --member=user:<you> --role=roles/config.admin --condition=None"
    exit 1
  fi
  info "All needed permissions are present."
  echo
}

# -----------------------------------------------------------------------------
# Inputs
# -----------------------------------------------------------------------------

resolve_inputs() {
  bold "Teardown inputs"

  require_command gcloud
  require_command kubectl
  require_command jq
  require_command curl

  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
  if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
    red "No active GCP project. Run: gcloud config set project YOUR_PROJECT"
    exit 1
  fi

  DEPLOYMENT_NAME="${DEPLOYMENT_NAME:-platforma}"
  IM_LOCATION="${IM_LOCATION:-europe-west1}"
  CLUSTER_NAME="${CLUSTER_NAME:-${DEPLOYMENT_NAME}-cluster}"
  PLATFORMA_NAMESPACE="${PLATFORMA_NAMESPACE:-platforma}"
  # Labels of the kept database disk. Must match terraform-platforma/app.tf
  # (storage class platforma-database-retain) and install.sh.
  DB_DISK_LABELS="platforma-installation=${CLUSTER_NAME},platforma-component=database"

  info "Project:        ${PROJECT_ID}"
  info "Deployment:     ${DEPLOYMENT_NAME}  (IM location: ${IM_LOCATION})"
  info "Cluster:        ${CLUSTER_NAME}"
  info "Namespace:      ${PLATFORMA_NAMESPACE}"
  echo
}

# -----------------------------------------------------------------------------
# PVC cleanup
# -----------------------------------------------------------------------------
# The chart annotates its PVCs with helm.sh/resource-policy=keep so production
# operators don't lose data on accidental 'helm uninstall'. For a full
# teardown we want them gone — otherwise the terraform helm provider hangs
# trying to delete the PVs (kubernetes.io/pv-protection finalizer holds the
# PV while a PVC is still Bound).
#
# Sequence:
#   1. Auto-detect the cluster's zone, fetch kubeconfig.
#   2. Scale the platforma Deployment to 0 and wait for pods to drain —
#      otherwise pvc-protection finalizer holds the PVCs while the pod is
#      still mounting them, and the force-clear fallback below would rip
#      volumes out from under a running, possibly-still-writing pod.
#   3. Delete the PVCs.
#   4. Poll up to 2 min for pvc-protection finalizers to clear naturally
#      (typical ~10s once no pods are mounting).
#   5. Force-remove finalizers as a last resort — safe at this point
#      because pods are gone and no writes are in flight.
cleanup_pvcs() {
  bold "Cleaning up chart PVCs before IM destroy"

  # Don't swallow stderr, and don't let 'set -e' kill the script on a failed
  # lookup: an expired credential or a missing IAM binding here used to exit 1
  # right after the section header with no message at all, which reads as "the
  # teardown is broken" rather than "log in again". Distinguish the three cases:
  # lookup failed, lookup succeeded and found nothing, lookup found the cluster.
  local zone zone_err zone_rc
  zone_err="$(mktemp)"
  zone="$(gcloud container clusters list \
    --project="${PROJECT_ID}" \
    --filter="name=${CLUSTER_NAME}" \
    --format="value(location)" 2>"${zone_err}" | head -1)" && zone_rc=0 || zone_rc=$?

  if (( zone_rc != 0 )); then
    red "Failed to list clusters in ${PROJECT_ID}:"
    sed 's/^/  /' "${zone_err}" >&2
    rm -f "${zone_err}"
    red "  → Cannot tell whether ${CLUSTER_NAME} still exists, so its PVCs may still"
    red "    hold PVs and stall the IM destroy for ~30 min. Refusing to continue blind."
    red "  → Most common cause is an expired credential: gcloud auth login"
    red "  → Then re-run: bash $0"
    exit 1
  fi
  rm -f "${zone_err}"

  if [[ -z "${zone}" ]]; then
    info "Cluster ${CLUSTER_NAME} not found in ${PROJECT_ID} — assuming already torn down or partially destroyed. Skipping PVC cleanup."
    echo
    return 0
  fi

  info "Authenticating kubectl to ${CLUSTER_NAME} (${zone})…"
  # --location accepts both zone (zonal cluster) and region (regional cluster)
  # identifiers; --zone would 400 on a regional cluster because gcloud's list
  # output 'value(location)' returns the region in that case.
  # Don't swallow stderr — a failure here (wrong perms, transient API) needs
  # to surface to the operator; otherwise 'set -e' exits silently.
  if ! gcloud container clusters get-credentials "${CLUSTER_NAME}" \
       --location="${zone}" --project="${PROJECT_ID}" --quiet; then
    red "Failed to fetch kubeconfig for ${CLUSTER_NAME} in ${zone}."
    red "Common causes: wrong project, missing container.clusters.get IAM, transient API."
    red "Skipping PVC cleanup; proceeding to IM delete (terraform will surface any remaining state)."
    echo
    return 0
  fi

  local ctx
  ctx=$(kubectl config current-context)

  # Scale the platforma Deployment to 0 BEFORE deleting PVCs. Without this,
  # the running pod mounts the PVCs and kubernetes.io/pvc-protection
  # finalizer holds them in 'Terminating' state until the pod is gone. The
  # poll loop below would never see them clear, fall through to the
  # force-finalizer-clear path, and rip PVCs out from under a still-writing
  # pod — risking data corruption on the database PVC and confused logs on
  # logs/workspace mounts.
  #
  # Match by label rather than name. The chart renders the Deployment as
  # '<release_name>-<chart_name>' unless one or both happen to be 'platforma'
  # (the terraform module's default). Targeting by name would silently skip
  # the scale step on any deployment that customised helm_release_name.
  # Track whether the chart's pods actually drained. If they did, the
  # force-finalizer-clear fallback below is safe (no writes in flight).
  # If they didn't, force-clearing PVCs while a pod is still writing risks
  # data corruption — refuse to do it and tell the operator how to recover
  # manually. Default 1 (no Deployment present ⇒ nothing was holding the
  # PVCs in the first place).
  local pods_drained=1

  local platforma_deploys
  platforma_deploys=$(kubectl --context "${ctx}" get deployment \
    -n "${PLATFORMA_NAMESPACE}" \
    -l app.kubernetes.io/name=platforma \
    --no-headers -o custom-columns=":metadata.name" 2>/dev/null || true)

  if [[ -n "${platforma_deploys}" ]]; then
    info "Scaling platforma Deployment(s) to 0 (releases PVC mounts): $(echo "${platforma_deploys}" | tr '\n' ' ')"
    kubectl --context "${ctx}" scale deployment \
      -n "${PLATFORMA_NAMESPACE}" \
      -l app.kubernetes.io/name=platforma \
      --replicas=0
    info "Waiting for platforma pods to terminate (graceful shutdown ~30-60s)…"
    if ! kubectl --context "${ctx}" wait \
           -l app.kubernetes.io/name=platforma \
           -n "${PLATFORMA_NAMESPACE}" \
           --for=delete pod --timeout=180s 2>/dev/null; then
      pods_drained=0
      warn "platforma pods didn't terminate within 3 min."
      warn "  → PVC delete may stick on pvc-protection finalizer."
      warn "  → Force-clear will be REFUSED to avoid data corruption on still-running pods."
    fi
  else
    info "No platforma Deployment in ${PLATFORMA_NAMESPACE} — pods can't be holding the PVCs."
  fi

  set_database_reclaim_policy "${ctx}"

  local pvcs
  pvcs=$(kubectl --context "${ctx}" get pvc -n "${PLATFORMA_NAMESPACE}" \
    --no-headers -o custom-columns=":metadata.name" 2>/dev/null || true)

  if [[ -z "${pvcs}" ]]; then
    info "No PVCs in ${PLATFORMA_NAMESPACE} namespace — nothing to clean."
    echo
    return 0
  fi

  info "Found PVCs: $(echo "${pvcs}" | tr '\n' ' ')"
  info "Deleting (kubernetes.io/pvc-protection finalizers will clear automatically — no pods are using them)…"

  # --wait=false because we'll poll below; gives uniform behavior even when
  # finalizers take longer than the default kubectl wait timeout.
  echo "${pvcs}" | xargs -I{} kubectl --context "${ctx}" delete pvc {} \
    -n "${PLATFORMA_NAMESPACE}" --wait=false --ignore-not-found 2>/dev/null

  # Poll for natural finalizer clearance (typical: 5-30s).
  local remaining
  for i in $(seq 1 24); do
    remaining=$(kubectl --context "${ctx}" get pvc -n "${PLATFORMA_NAMESPACE}" \
      --no-headers -o custom-columns=":metadata.name" 2>/dev/null | wc -l | tr -d ' ')
    if [[ "${remaining}" == "0" ]]; then
      info "All PVCs cleared."
      wait_database_disk_deleted "${ctx}"
      echo
      return 0
    fi
    info "  ${remaining} PVCs still terminating, sleeping 5s (${i}/24)…"
    sleep 5
  done

  # Force-clear safety guard: only patch finalizers=null when we know the
  # chart's pods drained cleanly. Otherwise removing pvc-protection on a
  # still-mounted PVC drops the volume out from under a running pod and
  # risks data corruption on a disk that the pod still writes to. Operator
  # gets a clear recovery path instead.
  if (( pods_drained == 0 )); then
    red "PVCs still bound after 2 min, AND platforma pods did not terminate cleanly earlier."
    red "  → Refusing to force-remove finalizers — risk of data corruption on still-running pods."
    red "  → Manual recovery:"
    red "      kubectl get pods -n ${PLATFORMA_NAMESPACE} -l app.kubernetes.io/name=platforma"
    red "      kubectl delete pod <pod-name> -n ${PLATFORMA_NAMESPACE} --force --grace-period=0"
    red "      bash $0      # re-run this script"
    exit 1
  fi

  # Pods drained (or never existed) — finalizers are stuck for unrelated
  # reasons (rare; CSI driver lost track of the volume etc.). Safe to
  # force-clear.
  warn "PVCs still present after 2 min — force-removing finalizers (pods are gone)."
  kubectl --context "${ctx}" get pvc -n "${PLATFORMA_NAMESPACE}" \
    --no-headers -o custom-columns=":metadata.name" 2>/dev/null | \
    xargs -I{} kubectl --context "${ctx}" patch pvc {} \
      -n "${PLATFORMA_NAMESPACE}" \
      -p '{"metadata":{"finalizers":null}}' --type=merge

  # And again, briefly, in case the API needed a moment.
  sleep 5
  remaining=$(kubectl --context "${ctx}" get pvc -n "${PLATFORMA_NAMESPACE}" \
    --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [[ "${remaining}" != "0" ]]; then
    warn "${remaining} PVCs still present after force-clear. Proceeding to IM destroy anyway — terraform will surface any remaining issue."
  fi
  wait_database_disk_deleted "${ctx}"
  echo
}

# -----------------------------------------------------------------------------
# Database disk: keep (Retain) or delete (Delete)
# -----------------------------------------------------------------------------
# The reclaim policy of the PV, not of the PVC, controls what happens to the
# persistent disk when the PVC is deleted. New installs use the
# "platforma-database-retain" storage class (Retain). Installs from older
# versions use "premium-rwo" (Delete). This function sets the policy that the
# operator selected on the PV, before cleanup_pvcs deletes the PVC:
#   - keep the data:       Retain. The disk stays after the cluster is deleted.
#   - delete all data:     Delete. The CSI driver deletes the disk with the PVC.
# In keep mode, if the policy cannot be set, the script stops: deleting the
# PVC could then delete the database.
DB_PV=""
KEPT_DB_DISK=""
set_database_reclaim_policy() {
  local ctx="$1"
  # A failed read must not look like "no database PVC": the PVCs are deleted
  # next, and an older database PV still has reclaim policy Delete.
  local pvc pvc_list
  if ! pvc_list="$(kubectl --context "${ctx}" get pvc -n "${PLATFORMA_NAMESPACE}" \
       -l app.kubernetes.io/component=database \
       --no-headers -o custom-columns=":metadata.name")"; then
    red "Cannot list the database PVC in ${PLATFORMA_NAMESPACE} (see the error above)."
    red "  → Stopping before any PVC is deleted. Re-run: bash $0"
    exit 1
  fi
  pvc="$(head -1 <<<"${pvc_list}")"
  if [[ -z "${pvc}" ]]; then
    info "No database PVC in ${PLATFORMA_NAMESPACE}."
    return 0
  fi
  if ! DB_PV="$(kubectl --context "${ctx}" get pvc "${pvc}" -n "${PLATFORMA_NAMESPACE}" \
       -o jsonpath='{.spec.volumeName}')"; then
    red "Cannot read the database PVC ${pvc} (see the error above)."
    red "  → Stopping before any PVC is deleted. Re-run: bash $0"
    exit 1
  fi
  if [[ -z "${DB_PV}" ]]; then
    info "Database PVC ${pvc} has no volume. No disk to keep."
    return 0
  fi

  local policy="Retain"
  [[ "${DELETE_DATA}" == "true" ]] && policy="Delete"
  info "Setting reclaim policy ${policy} on the database PV ${DB_PV}…"
  local current
  kubectl --context "${ctx}" patch pv "${DB_PV}" --type=merge \
    -p "{\"spec\":{\"persistentVolumeReclaimPolicy\":\"${policy}\"}}" >/dev/null || true
  current=$(kubectl --context "${ctx}" get pv "${DB_PV}" \
    -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null || true)
  if [[ "${current}" != "${policy}" ]]; then
    red "Cannot set reclaim policy ${policy} on PV ${DB_PV} (it is '${current}')."
    if [[ "${DELETE_DATA}" != "true" ]]; then
      red "  → Stopping: deleting the database PVC now could delete the database disk."
      red "  → Check your permissions (persistentvolumes patch), then re-run: bash $0"
      exit 1
    fi
    warn "The database disk can stay after the teardown. Delete it manually (see the end of the output)."
  fi
  # The PD CSI volume handle is projects/<project>/zones/<zone>/disks/<name>.
  KEPT_DB_DISK=$(kubectl --context "${ctx}" get pv "${DB_PV}" \
    -o jsonpath='{.spec.csi.volumeHandle}' 2>/dev/null || true)
  if [[ "${DELETE_DATA}" != "true" && -n "${KEPT_DB_DISK}" ]]; then
    info "Database disk is kept: ${KEPT_DB_DISK}"
    label_database_disk
  fi
  return 0
}

# GKE removes its goog-k8s-* labels from a disk when the cluster is deleted,
# so the kept disk gets labels of its own, before the cluster goes. All later
# lookups (re-run, install.sh, DELETE_ALL_DATA) use these labels. New installs
# get them from the platforma-database-retain storage class already.
DB_DISK_LABELS=""
label_database_disk() {
  local name="${KEPT_DB_DISK##*/disks/}"
  local zone
  zone="$(echo "${KEPT_DB_DISK}" | sed -n 's|.*/zones/\([^/]*\)/.*|\1|p')"
  if [[ -z "${name}" || -z "${zone}" ]]; then
    red "Cannot read the disk name and zone from '${KEPT_DB_DISK}'."
    red "  → Stopping before any delete. Re-run: bash $0"
    exit 1
  fi
  info "Labelling the database disk ${name} (${DB_DISK_LABELS})…"
  if ! gcloud compute disks add-labels "${name}" --zone="${zone}" \
       --labels="${DB_DISK_LABELS}" --project="${PROJECT_ID}" --quiet >/dev/null; then
    red "Cannot label the database disk ${name}."
    red "  → Without the labels, the disk cannot be found after the cluster is deleted."
    red "  → Stopping before any delete. Check compute.disks.setLabels, then re-run: bash $0"
    exit 1
  fi
}

# In delete mode, wait until the CSI driver deletes the database disk (the PV
# goes away after the disk). The cluster must exist while it does this.
wait_database_disk_deleted() {
  local ctx="$1"
  [[ "${DELETE_DATA}" == "true" && -n "${DB_PV}" ]] || return 0
  local i
  for i in $(seq 1 24); do
    if ! kubectl --context "${ctx}" get pv "${DB_PV}" >/dev/null 2>&1; then
      info "Database disk deleted."
      KEPT_DB_DISK=""
      return 0
    fi
    sleep 5
  done
  warn "PV ${DB_PV} is still present after 2 min. The disk can stay: ${KEPT_DB_DISK}"
}

# -----------------------------------------------------------------------------
# Delete all data: empty primary GCS bucket(s)
# -----------------------------------------------------------------------------
# Runs only in the delete-all-data mode (DELETE_ALL_DATA=true).
# google_storage_bucket.primary has force_destroy=false unless the operator
# set GCS_FORCE_DESTROY=true at install, so terraform cannot delete a bucket
# that holds objects. Empty it here, after cleanup_pvcs scaled Platforma to 0
# (nothing writes to it) and before the infra IM delete that owns the bucket.
#
# The bucket name is platforma-<CLUSTER_NAME>-<random>, so
# 'platforma-<CLUSTER_NAME>-' is the exact prefix.
empty_primary_buckets() {
  bold "Emptying deployment GCS bucket(s) before infra destroy"

  local buckets
  buckets=$(gcloud storage buckets list --project="${PROJECT_ID}" \
    --format='value(name)' 2>/dev/null | grep "^platforma-${CLUSTER_NAME}-" || true)

  if [[ -z "${buckets}" ]]; then
    info "No platforma-${CLUSTER_NAME}-* bucket found — nothing to empty."
    echo
    return 0
  fi

  local bucket
  for bucket in ${buckets}; do
    info "Emptying gs://${bucket}…"
    # Best-effort: an empty bucket returns non-zero, not an error.
    gcloud storage rm -r "gs://${bucket}/**" --project="${PROJECT_ID}" --quiet 2>/dev/null \
      || info "  (nothing to remove)"
  done
  echo
}

# -----------------------------------------------------------------------------
# Keep the data: remove the kept resources from the infra Terraform state
# -----------------------------------------------------------------------------
# 'gcloud infra-manager deployments delete' runs 'terraform destroy' on all
# resources in the deployment's state. Resources that are not in the state
# are not deleted. This is the IM equivalent of 'terraform state rm':
#   lock → export state → remove the kept resources → import state → unlock.
# The imported state takes effect when the deployment is unlocked.
#
# Kept resources (terraform-infra):
#   google_storage_bucket.primary                       the primary bucket
#   google_filestore_instance.workspace                 the workspace
#   google_compute_network.vpc                          the Filestore instance
#   google_compute_global_address.private_service_access  is attached to this
#   google_service_networking_connection.psa            network; the network
#                                                       cannot be deleted
#                                                       while it exists
# Idempotent: when none of these is in the state, nothing changes.
KEEP_TF_RESOURCES='[
  "google_storage_bucket.primary",
  "google_filestore_instance.workspace",
  "google_compute_network.vpc",
  "google_compute_global_address.private_service_access",
  "google_service_networking_connection.psa"
]'
KEPT_BUCKET=""
KEPT_FILESTORE=""
KEPT_FILESTORE_LOCATION=""
KEPT_VPC=""
KEPT_PSA_RANGE=""
IM_LOCK_DEPLOYMENT=""
IM_LOCK_ID=""

# Unlocks the deployment if the script stops while it holds the lock. A
# deployment that stays locked cannot be changed or deleted.
release_im_lock() {
  if [[ -n "${IM_LOCK_ID}" ]]; then
    gcloud infra-manager deployments unlock "${IM_LOCK_DEPLOYMENT}" \
      --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
      --lock-id="${IM_LOCK_ID}" --quiet >/dev/null 2>&1 \
      || red "Could not unlock ${IM_LOCK_DEPLOYMENT}. Run: gcloud infra-manager deployments unlock ${IM_LOCK_DEPLOYMENT} --location=${IM_LOCATION} --project=${PROJECT_ID} --lock-id=${IM_LOCK_ID}"
    IM_LOCK_ID=""
  fi
}

# kept_count <state-file>: number of kept resources in a Terraform state file.
kept_count() {
  jq --argjson keep "${KEEP_TF_RESOURCES}" \
    '[.resources[] | select(.mode == "managed" and ((.type + "." + .name) as $id | $keep | index($id)))] | length' "$1"
}

# valid_state <state-file>: the file is JSON with the structure of a Terraform
# state (version 4, a lineage, a serial and a resources array).
valid_state() {
  jq -e '(.version == 4) and (.lineage | type == "string") and (.serial | type == "number")
         and (.resources | type == "array")' "$1" >/dev/null 2>&1
}

# stop_before_import <message>: unlocks, keeps the backup and stops. Nothing
# was changed in the deployment.
stop_before_import() {
  red "$1"
  red "  → The state of the deployment was NOT changed and nothing was deleted."
  red "  → Backup of the exported state: ${STATE_WORKDIR}/state.backup.json"
  release_im_lock
  trap - EXIT
  exit 1
}

# lock_deployment <deployment>: takes the IM lock and sets IM_LOCK_ID.
lock_deployment() {
  IM_LOCK_DEPLOYMENT="$1"
  # Never take over a lock that exists: another run can hold it.
  local lock_err
  lock_err="$(mktemp)"
  if ! gcloud infra-manager deployments lock "$1" \
       --location="${IM_LOCATION}" --project="${PROJECT_ID}" --quiet >/dev/null 2>"${lock_err}"; then
    if grep -q "PERMISSION_DENIED" "${lock_err}"; then
      red "Cannot lock IM deployment $1: permission config.deployments.lock is missing."
      red "  It is in roles/config.admin. Nothing was changed. Grant it and re-run:"
      red "      gcloud projects add-iam-policy-binding ${PROJECT_ID} \\"
      red "        --member=user:<you> --role=roles/config.admin --condition=None"
    else
      sed 's/^/  /' "${lock_err}" >&2
      red "Cannot lock IM deployment $1. Another run can hold the lock. Nothing was changed."
      red "  → If no other install.sh or teardown.sh runs, release the old lock and re-run:"
      red "      gcloud infra-manager deployments unlock $1 --location=${IM_LOCATION} --project=${PROJECT_ID} \\"
      red "        --lock-id=\$(gcloud infra-manager deployments export-lock $1 --location=${IM_LOCATION} --project=${PROJECT_ID} --format='get(lockId)')"
    fi
    rm -f "${lock_err}"
    exit 1
  fi
  rm -f "${lock_err}"
  IM_LOCK_ID="$(gcloud infra-manager deployments export-lock "$1" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --format='get(lockId)' 2>/dev/null || true)"
  if [[ -z "${IM_LOCK_ID}" ]]; then
    red "Could not get the lock of $1. Nothing was changed."
    exit 1
  fi
  trap release_im_lock EXIT
}

# export_state <deployment> <file>: downloads the current state (needs the lock).
export_state() {
  local url
  url="$(gcloud infra-manager deployments export-statefile "$1" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --format='get(signedUri)')"
  http_retry "State download" "${url}" > "$2"
}

STATE_WORKDIR=""
forget_kept_resources() {
  local deployment_name="$1"
  bold "Removing the kept resources from the state of ${deployment_name}"

  # Only a confirmed NOT_FOUND means "nothing to change". Any other error
  # stops the run: submit_im_delete would then delete a deployment that still
  # has the kept resources in its state.
  local state describe_err
  describe_err="$(mktemp)"
  state="$(gcloud infra-manager deployments describe "${deployment_name}" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --format="value(state)" 2>"${describe_err}")" || state=""
  if [[ -z "${state}" ]]; then
    if grep -qE "(NOT_FOUND|was not found|does not exist)" "${describe_err}"; then
      rm -f "${describe_err}"
      info "IM deployment ${deployment_name} not found. Nothing to change."
      echo
      return 0
    fi
    red "Cannot read IM deployment ${deployment_name}:"
    sed 's/^/  /' "${describe_err}" >&2
    rm -f "${describe_err}"
    red "  → Stopping before the delete: the kept resources are still in its state."
    red "  → Re-run: bash $0"
    exit 1
  fi
  rm -f "${describe_err}"
  case "${state}" in
    DELETING|DELETED)
      # Most likely an interrupted run of this script that already removed
      # the kept resources from the state. submit_im_delete waits for it.
      warn "IM deployment ${deployment_name} is already ${state}. The state cannot be changed now."
      echo
      return 0
      ;;
  esac

  local workdir
  workdir="$(mktemp -d)"
  STATE_WORKDIR="${workdir}"

  lock_deployment "${deployment_name}"
  export_state "${deployment_name}" "${workdir}/state.json"
  cp "${workdir}/state.json" "${workdir}/state.backup.json"
  valid_state "${workdir}/state.json" \
    || stop_before_import "The exported state of ${deployment_name} is not a valid Terraform state."

  # Names of the kept resources, for the summary at the end.
  attr() {
    jq -r --arg t "$1" --arg n "$2" --arg a "$3" \
      '[.resources[]? | select(.mode == "managed" and .type == $t and .name == $n)
        | .instances[0].attributes[$a] // empty] | first // empty' "${workdir}/state.json"
  }
  KEPT_BUCKET="$(attr google_storage_bucket primary name)"
  KEPT_FILESTORE="$(attr google_filestore_instance workspace name)"
  KEPT_FILESTORE_LOCATION="$(attr google_filestore_instance workspace location)"
  KEPT_VPC="$(attr google_compute_network vpc name)"
  record_kept_vpc
  KEPT_PSA_RANGE="$(attr google_compute_global_address private_service_access name)"

  local found
  found="$(kept_count "${workdir}/state.json")"
  if [[ "${found}" == "0" ]]; then
    info "The kept resources are not in the state (already removed). Nothing to change."
    STATE_IMPORTED="${deployment_name}"
    release_im_lock
    trap - EXIT
    echo
    return 0
  fi

  # Remove the kept resources. A new serial tells Terraform that the state changed.
  jq --argjson keep "${KEEP_TF_RESOURCES}" \
    '.resources |= map(select((.mode == "managed" and ((.type + "." + .name) as $id | $keep | index($id))) | not))
     | .serial += 1' \
    "${workdir}/state.json" > "${workdir}/state.new.json"

  # Check the edited state before it goes to the deployment: valid JSON with
  # the state structure, the same lineage, exactly the kept resources removed
  # and no other resource changed.
  valid_state "${workdir}/state.new.json" \
    || stop_before_import "The edited state is not a valid Terraform state."
  local old_total new_total left lineage_ok
  old_total="$(jq '.resources | length' "${workdir}/state.json")"
  new_total="$(jq '.resources | length' "${workdir}/state.new.json")"
  left="$(kept_count "${workdir}/state.new.json")"
  lineage_ok="$(jq -n --slurpfile a "${workdir}/state.json" --slurpfile b "${workdir}/state.new.json" \
    '$a[0].lineage == $b[0].lineage')"
  if [[ "${left}" != "0" ]]; then
    stop_before_import "The edited state still has ${left} kept resource(s)."
  fi
  if (( old_total - new_total != found )); then
    stop_before_import "The edit removed $(( old_total - new_total )) resource(s), expected ${found}."
  fi
  if [[ "${lineage_ok}" != "true" ]]; then
    stop_before_import "The edited state has another lineage."
  fi

  local url
  url="$(gcloud infra-manager deployments import-statefile "${deployment_name}" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --lock-id="${IM_LOCK_ID}" --format='get(signedUri)')"
  http_retry "State upload" -X PUT --upload-file "${workdir}/state.new.json" "${url}" >/dev/null

  # The imported state takes effect on unlock.
  release_im_lock
  trap - EXIT

  # Check that the deployment now uses the edited state: export it again. If
  # the kept resources are still in it, the infra delete would delete them.
  lock_deployment "${deployment_name}"
  export_state "${deployment_name}" "${workdir}/state.check.json"
  release_im_lock
  trap - EXIT
  if ! valid_state "${workdir}/state.check.json" \
     || [[ "$(kept_count "${workdir}/state.check.json")" != "0" ]]; then
    red "After the import, the state of ${deployment_name} still has the kept resources"
    red "(or cannot be read). Stopping BEFORE the infra delete: it would delete the data."
    red "  → Backup of the original state: ${workdir}/state.backup.json"
    red "  → Re-run: bash $0"
    exit 1
  fi

  STATE_IMPORTED="${deployment_name}"
  info "Removed ${found} resource(s) from the state (verified). A backup of the old state: ${workdir}/state.backup.json"
  echo
}

# -----------------------------------------------------------------------------
# Kept data: find, show, delete
# -----------------------------------------------------------------------------
# discover_leftovers fills the KEPT_* values that are still empty. It finds
# the kept resources by their labels and names, so it also works on a re-run
# (an earlier run removed them from the state and the cluster is gone):
#   bucket         label cluster=<CLUSTER_NAME>
#   Filestore      <CLUSTER_NAME>-workspace, in any location
#   VPC network    the network of that Filestore instance (else from the state)
#   PSA range      <VPC>-psa
#   database disk  label goog-k8s-cluster-name=<CLUSTER_NAME>, created for a
#                  PVC whose name ends with "-database"
# KEPT_BUCKET and KEPT_DB_DISKS can hold more than one entry (one per line;
# a disk line is "<name> <zone>").
#
# A list that cannot be read is recorded in DISCOVERY_ERRORS: then the result
# is not complete, and the script never reports that no kept data is left.
#
# The VPC network has no labels, and after the Filestore instance is deleted
# nothing points to it. So its name is also recorded in KEPT_VPC_RECORD (in
# $HOME, which Cloud Shell keeps between sessions) until it is deleted.
# KEPT_VPC_NAME=<network> gives the name by hand.
KEPT_DB_DISKS=""
DISCOVERY_ERRORS=()
KEPT_VPC_RECORD=""

kept_vpc_record_path() {
  printf '%s/.platforma-teardown/%s-%s.vpc' "${HOME}" "${PROJECT_ID}" "${CLUSTER_NAME}"
}

record_kept_vpc() {
  [[ -n "${KEPT_VPC}" ]] || return 0
  KEPT_VPC_RECORD="$(kept_vpc_record_path)"
  if ! { mkdir -p "$(dirname "${KEPT_VPC_RECORD}")" \
         && printf '%s\n' "${KEPT_VPC}" > "${KEPT_VPC_RECORD}"; } 2>/dev/null; then
    warn "Cannot write ${KEPT_VPC_RECORD}. Note the VPC network name: ${KEPT_VPC}"
  fi
}

# network_state <name>: prints "exists", "absent" or "unknown" (read error).
network_state() {
  local err
  err="$(gcloud compute networks describe "$1" --project="${PROJECT_ID}" 2>&1 >/dev/null)" \
    && { echo exists; return 0; }
  if grep -qE "(NOT_FOUND|was not found|notFound)" <<<"${err}"; then
    echo absent
  else
    echo unknown
  fi
}

discover_leftovers() {
  if [[ -z "${KEPT_BUCKET}" ]]; then
    if ! KEPT_BUCKET="$(gcloud storage buckets list --project="${PROJECT_ID}" \
         --filter="labels.cluster=${CLUSTER_NAME}" --format='value(name)' 2>/dev/null)"; then
      KEPT_BUCKET=""
      DISCOVERY_ERRORS+=("buckets (gcloud storage buckets list)")
    fi
  fi

  local fs_json
  if ! fs_json="$(gcloud filestore instances list --project="${PROJECT_ID}" --format=json 2>/dev/null)"; then
    fs_json='[]'
    DISCOVERY_ERRORS+=("Filestore instances (gcloud filestore instances list)")
  fi
  # .name is projects/<p>/locations/<location>/instances/<name>.
  local fs_line
  fs_line="$(jq -r --arg n "${CLUSTER_NAME}-workspace" \
    '[.[]? | select((.name | split("/") | last) == $n)] | first
     | if . == null then empty else
         [(.name | split("/") | last), (.name | split("/") | .[3]), (.networks[0].network // "" | split("/") | last)] | @tsv
       end' <<<"${fs_json}" 2>/dev/null || true)"
  if [[ -n "${fs_line}" ]]; then
    local fs_net
    IFS=$'\t' read -r KEPT_FILESTORE KEPT_FILESTORE_LOCATION fs_net <<<"${fs_line}"
    [[ -z "${KEPT_VPC}" && -n "${fs_net}" ]] && KEPT_VPC="${fs_net}"
  fi
  [[ -z "${KEPT_VPC}" && -n "${KEPT_VPC_NAME:-}" ]] && KEPT_VPC="${KEPT_VPC_NAME}"
  if [[ -z "${KEPT_VPC}" && -f "$(kept_vpc_record_path)" ]]; then
    local recorded
    recorded="$(head -1 "$(kept_vpc_record_path)")"
    case "$(network_state "${recorded}")" in
      exists)  KEPT_VPC="${recorded}" ;;
      absent)  rm -f "$(kept_vpc_record_path)" ;;
      *)       DISCOVERY_ERRORS+=("VPC network ${recorded} (gcloud compute networks describe)") ;;
    esac
  fi
  record_kept_vpc

  if [[ -n "${KEPT_VPC}" && -z "${KEPT_PSA_RANGE}" ]] \
     && gcloud compute addresses describe "${KEPT_VPC}-psa" --global \
          --project="${PROJECT_ID}" >/dev/null 2>&1; then
    KEPT_PSA_RANGE="${KEPT_VPC}-psa"
  fi

  if [[ -z "${KEPT_DB_DISKS}" ]]; then
    # Our own labels (set by the storage class or by label_database_disk).
    # While the cluster exists, also the GKE cluster label plus the PVC name
    # that the PD CSI driver writes into the description.
    local own goog
    if ! own="$(gcloud compute disks list --project="${PROJECT_ID}" \
         --filter="labels.platforma-installation=${CLUSTER_NAME} AND labels.platforma-component=database" \
         --format=json 2>/dev/null)"; then
      own='[]'
      DISCOVERY_ERRORS+=("database disks (gcloud compute disks list)")
    fi
    if ! goog="$(gcloud compute disks list --project="${PROJECT_ID}" \
         --filter="labels.goog-k8s-cluster-name=${CLUSTER_NAME}" --format=json 2>/dev/null)"; then
      goog='[]'
      DISCOVERY_ERRORS+=("database disks (gcloud compute disks list)")
    fi
    KEPT_DB_DISKS="$( {
      jq -r '.[]? | "\(.name) \(.zone | split("/") | last)"' <<<"${own}"
      jq -r '.[]? | select((.description // "") | test("created-for/pvc/name\":\"[^\"]*-database\""))
               | "\(.name) \(.zone | split("/") | last)"' <<<"${goog}"
    } | sort -u)"
  fi
  [[ -z "${KEPT_SECRETS}" ]] && discover_installer_secrets
  if [[ -z "${KEPT_DB_DISKS}" && -n "${KEPT_DB_DISK}" ]]; then
    # The PV volume handle: projects/<project>/zones/<zone>/disks/<name>.
    KEPT_DB_DISKS="${KEPT_DB_DISK##*/disks/} $(echo "${KEPT_DB_DISK}" | sed -n 's|.*/zones/\([^/]*\)/.*|\1|p')"
  fi
}

# unlabelled_db_disks [zone]: database disks that have no owner: no users,
# no platforma-installation label, created for a PVC "*-database" in
# PLATFORMA_NAMESPACE. An older teardown.sh kept such disks without labels.
# They can belong to this installation or to another one in the project, so
# the script never deletes them; it only reports them. One line per disk:
# "<name> <zone>".
# Returns 1 when the disk list cannot be read (the caller records the error:
# it runs in a subshell).
unlabelled_db_disks() {
  local zone="${1:-}" all
  all="$(gcloud compute disks list --project="${PROJECT_ID}" --format=json 2>/dev/null)" || return 1
  jq -r --arg ns "${PLATFORMA_NAMESPACE}" --arg zone "${zone}" '
        .[]? | select(((.users // []) | length) == 0)
        | select((.labels // {})["platforma-installation"] == null)
        | select((.description // "") | test("created-for/pvc/name\":\"[^\"]*-database\""))
        | select((.description // "") | contains("created-for/pvc/namespace\":\"" + $ns + "\""))
        | (.zone | split("/") | last) as $z
        | select($zone == "" or ($z | startswith($zone)))
        | "\(.name) \($z)"' <<<"${all}"
}

# discover_installer_secrets fills KEPT_SECRETS (one name per line): the
# Secret Manager secrets that install.sh created for this installation —
# the master secret, the admin password, the license key, the sign-in secrets
# and the data-library keys (<CLUSTER_NAME>-<name>). A secret counts when it
# has the label platforma-installation=<CLUSTER_NAME> (install.sh sets it) or
# one of the exact names that install.sh uses (secrets of older versions have
# no label). Never by the name prefix alone: another installation's name can
# start with the same text.
KEPT_SECRETS=""
discover_installer_secrets() {
  local labelled named
  if ! labelled="$(gcloud secrets list --project="${PROJECT_ID}" \
       --filter="labels.platforma-installation=${CLUSTER_NAME}" --format='value(name)' 2>/dev/null)"; then
    DISCOVERY_ERRORS+=("Secret Manager secrets (gcloud secrets list)")
    return 0
  fi
  if ! named="$(gcloud secrets list --project="${PROJECT_ID}" \
       --format='value(name)' 2>/dev/null)"; then
    DISCOVERY_ERRORS+=("Secret Manager secrets (gcloud secrets list)")
    return 0
  fi
  local c="${CLUSTER_NAME}"
  KEPT_SECRETS="$( {
    printf '%s\n' "${labelled}"
    printf '%s\n' "${named}" | sed 's|.*/||' | grep -E \
      "^${c}-(platforma-master-secret|admin-password|license-key|htpasswd|ldap-search-password|google-client-secret|datasource-[A-Za-z0-9_-]+-(access|secret)-key)\$"
  } | sed 's|.*/||' | awk 'NF' | sort -u || true)"
}

kept_anything() {
  [[ -n "${KEPT_BUCKET}${KEPT_FILESTORE}${KEPT_DB_DISKS}${KEPT_VPC}${KEPT_SECRETS}" ]]
}

# list_leftovers: one line per resource, for the summary and the error.
list_leftovers() {
  local b d
  for b in ${KEPT_BUCKET}; do echo "    Bucket:          gs://${b}"; done
  [[ -n "${KEPT_FILESTORE}" ]] && echo "    Filestore:       ${KEPT_FILESTORE}  (location ${KEPT_FILESTORE_LOCATION})"
  while read -r d; do
    [[ -n "${d}" ]] && echo "    Database disk:   ${d% *}  (zone ${d#* })"
  done <<<"${KEPT_DB_DISKS}"
  while read -r d; do
    [[ -n "${d}" ]] && echo "    Secret Manager:  ${d}"
  done <<<"${KEPT_SECRETS}"
  if [[ -n "${KEPT_VPC}" ]]; then
    echo "    VPC network:     ${KEPT_VPC}  (with ${KEPT_PSA_RANGE:-its PSA range} and the peering; the Filestore instance needs them)"
  fi
  return 0
}

# delete_commands: the gcloud commands that delete the kept data.
delete_commands() {
  local b d
  for b in ${KEPT_BUCKET}; do echo "  gcloud storage rm -r gs://${b} --project=${PROJECT_ID}"; done
  [[ -n "${KEPT_FILESTORE}" ]] && echo "  gcloud filestore instances delete ${KEPT_FILESTORE} --location=${KEPT_FILESTORE_LOCATION} --project=${PROJECT_ID}"
  while read -r d; do
    [[ -n "${d}" ]] && echo "  gcloud compute disks delete ${d% *} --zone=${d#* } --project=${PROJECT_ID}"
  done <<<"${KEPT_DB_DISKS}"
  while read -r d; do
    [[ -n "${d}" ]] && echo "  gcloud secrets delete ${d} --project=${PROJECT_ID}"
  done <<<"${KEPT_SECRETS}"
  if [[ -n "${KEPT_VPC}" ]]; then
    echo "  # After the Filestore instance is deleted:"
    echo "  gcloud services vpc-peerings delete --network=${KEPT_VPC} --service=servicenetworking.googleapis.com --project=${PROJECT_ID}"
    [[ -n "${KEPT_PSA_RANGE}" ]] && echo "  gcloud compute addresses delete ${KEPT_PSA_RANGE} --global --project=${PROJECT_ID}"
    echo "  gcloud compute networks delete ${KEPT_VPC} --project=${PROJECT_ID}"
  fi
  return 0
}

# stop_on_discovery_errors <what was done>: a list that could not be read
# makes the result incomplete; never report success then.
stop_on_discovery_errors() {
  (( ${#DISCOVERY_ERRORS[@]} == 0 )) && return 0
  red "Cannot read: ${DISCOVERY_ERRORS[*]}."
  red "  → $1 The result is not complete, so the script stops."
  red "  → Check the permissions and the APIs, then re-run: DELETE_ALL_DATA=true bash $0"
  exit 1
}

reset_leftovers() {
  KEPT_BUCKET="" KEPT_FILESTORE="" KEPT_FILESTORE_LOCATION="" KEPT_VPC="" KEPT_PSA_RANGE=""
  KEPT_DB_DISK="" KEPT_DB_DISKS="" KEPT_SECRETS=""
}

# Delete-all mode, after the IM deletes: delete what an earlier keep-mode
# teardown (or a failed delete) left, then check that nothing stays. The VPC
# network is deleted only when it was found through the kept Filestore
# instance or the state, never by its name alone.
delete_leftovers() {
  bold "Deleting kept data that is not in any IM deployment"
  DISCOVERY_ERRORS=()
  discover_leftovers
  stop_on_discovery_errors "Nothing was deleted in this step."
  if ! kept_anything; then
    info "None found."
    echo
    # Disks that an older teardown.sh kept without labels are not found
    # above; report them here too (check_unlabelled_db_disks exits 1).
    check_unlabelled_db_disks ""
    return 0
  fi
  list_leftovers

  local b d fs_failed=false
  for b in ${KEPT_BUCKET}; do
    info "Deleting gs://${b} with its objects…"
    gcloud storage rm -r "gs://${b}" --project="${PROJECT_ID}" --quiet || warn "Could not delete gs://${b}."
  done
  if [[ -n "${KEPT_FILESTORE}" ]]; then
    info "Deleting Filestore ${KEPT_FILESTORE} (${KEPT_FILESTORE_LOCATION}); this takes some minutes…"
    gcloud filestore instances delete "${KEPT_FILESTORE}" --location="${KEPT_FILESTORE_LOCATION}" \
      --project="${PROJECT_ID}" --quiet || { warn "Could not delete Filestore ${KEPT_FILESTORE}."; fs_failed=true; }
  fi
  while read -r d; do
    [[ -z "${d}" ]] && continue
    info "Deleting disk ${d% *} (${d#* })…"
    gcloud compute disks delete "${d% *}" --zone="${d#* }" --project="${PROJECT_ID}" --quiet \
      || warn "Could not delete disk ${d% *}."
  done <<<"${KEPT_DB_DISKS}"
  while read -r d; do
    [[ -z "${d}" ]] && continue
    info "Deleting the Secret Manager secret ${d}…"
    gcloud secrets delete "${d}" --project="${PROJECT_ID}" --quiet \
      || warn "Could not delete the secret ${d}."
  done <<<"${KEPT_SECRETS}"
  if [[ -n "${KEPT_VPC}" && "${fs_failed}" == "true" ]]; then
    warn "Not deleting the VPC network ${KEPT_VPC}: the Filestore instance still uses it."
  elif [[ -n "${KEPT_VPC}" ]]; then
    info "Deleting the PSA peering, the PSA range and the VPC network ${KEPT_VPC}…"
    gcloud services vpc-peerings delete --network="${KEPT_VPC}" \
      --service=servicenetworking.googleapis.com --project="${PROJECT_ID}" --quiet \
      || warn "Could not delete the PSA peering of ${KEPT_VPC}."
    if [[ -n "${KEPT_PSA_RANGE}" ]]; then
      gcloud compute addresses delete "${KEPT_PSA_RANGE}" --global --project="${PROJECT_ID}" --quiet \
        || warn "Could not delete the range ${KEPT_PSA_RANGE}."
    fi
    gcloud compute networks delete "${KEPT_VPC}" --project="${PROJECT_ID}" --quiet \
      || warn "Could not delete the network ${KEPT_VPC}."
  fi
  echo

  # Check: find everything again. The VPC is checked by its name.
  local vpc="${KEPT_VPC}" zone="${KEPT_FILESTORE_LOCATION}"
  reset_leftovers
  DISCOVERY_ERRORS=()
  discover_leftovers
  if [[ -n "${vpc}" ]]; then
    case "$(network_state "${vpc}")" in
      exists) KEPT_VPC="${vpc}"; record_kept_vpc ;;
      absent) rm -f "$(kept_vpc_record_path)" ;;
      *)      DISCOVERY_ERRORS+=("VPC network ${vpc} (gcloud compute networks describe)") ;;
    esac
  fi
  if kept_anything; then
    red "These resources were NOT deleted:"
    list_leftovers >&2
    red "  → Fix the errors above and re-run: DELETE_ALL_DATA=true bash $0"
    [[ -n "${KEPT_VPC}" ]] && red "    (the VPC name is recorded in $(kept_vpc_record_path); or add KEPT_VPC_NAME=${KEPT_VPC})"
    red "  → Or delete them by hand:"
    delete_commands >&2
    exit 1
  fi
  stop_on_discovery_errors "Some data was deleted, but the check after the delete failed."
  check_unlabelled_db_disks "${zone}"
  info "All kept data is deleted (checked by labels, names and unowned database disks)."
  echo
}

# check_unlabelled_db_disks <zone>: exits 1 when database disks without an
# owner and without the platforma-installation label exist (or the disk list
# cannot be read). The script never deletes them.
check_unlabelled_db_disks() {
  local unlabelled d
  unlabelled="$(unlabelled_db_disks "$1")" \
    || DISCOVERY_ERRORS+=("unlabelled database disks (gcloud compute disks list)")
  stop_on_discovery_errors "The check for unlabelled database disks failed."
  [[ -z "${unlabelled}" ]] && return 0
  red "These database disks have no owner and no platforma-installation label:"
  while read -r d; do red "    ${d% *}  (zone ${d#* })"; done <<<"${unlabelled}"
  red "  An older teardown.sh can have kept them for this installation, but they"
  red "  can also belong to another one in the project. The script does not"
  red "  delete them. Check each (gcloud compute disks describe), then:"
  while read -r d; do red "    gcloud compute disks delete ${d% *} --zone=${d#* } --project=${PROJECT_ID}"; done <<<"${unlabelled}"
  exit 1
}

print_kept_summary() {
  discover_leftovers
  bold "Kept customer data"
  if ! kept_anything; then
    echo "    (none found)"
    echo
    return 0
  fi
  echo "  The teardown did not delete these resources. They keep costing money."
  list_leftovers
  echo
  echo "  A new install.sh run with the same names stops while these resources exist."
  echo "  Delete them, or install with another DEPLOYMENT_NAME and RESOURCE_NAME_PREFIX."
  echo "  To delete them all with this script: DELETE_ALL_DATA=true bash $0"
  echo
  bold "To delete the kept data by hand (this cannot be undone)"
  delete_commands
  echo
  local unlabelled d
  unlabelled="$(unlabelled_db_disks "${KEPT_FILESTORE_LOCATION}")" \
    || DISCOVERY_ERRORS+=("unlabelled database disks (gcloud compute disks list)")
  if (( ${#DISCOVERY_ERRORS[@]} > 0 )); then
    warn "This list can be incomplete. Cannot read: ${DISCOVERY_ERRORS[*]}."
    echo
  fi
  if [[ -n "${unlabelled}" ]]; then
    warn "Database disks without an owner and without labels (an older teardown.sh"
    warn "can have kept them; they can also belong to another installation):"
    while read -r d; do echo "    ${d% *}  (zone ${d#* })"; done <<<"${unlabelled}"
    echo
  fi
}

# -----------------------------------------------------------------------------
# Submit IM delete
# -----------------------------------------------------------------------------

# submit_im_delete <deployment_name>
# Idempotent: returns silently if the deployment doesn't exist. Called
# twice from main() — first for the platforma deployment, then for infra,
# so the GKE Gateway controller releases its GFE-side resources (target
# proxies, backend services, NEGs) before the certmap they reference is
# destroyed by the infra deployment.
submit_im_delete() {
  local deployment_name="$1"
  bold "Submitting IM destroy for ${deployment_name}"

  # describe stdout = state; stderr captured separately so we can distinguish
  # 'deployment does not exist' (404) from transient API errors that we
  # shouldn't silently treat as "nothing to delete".
  local state stderr_out
  stderr_out="$(mktemp)"
  state="$(gcloud infra-manager deployments describe "${deployment_name}" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --format="value(state)" 2>"${stderr_out}")" || state=""

  if [[ -z "${state}" ]]; then
    if grep -qE "(NOT_FOUND|was not found|does not exist)" "${stderr_out}"; then
      info "IM deployment ${deployment_name} not found in ${IM_LOCATION}. Nothing to delete."
      rm -f "${stderr_out}"
      return 0
    fi
    red "Failed to describe IM deployment ${deployment_name}:"
    sed 's/^/  /' "${stderr_out}" >&2
    rm -f "${stderr_out}"
    red "  → Retry once the underlying issue is fixed; the deployment is unchanged."
    exit 1
  fi
  rm -f "${stderr_out}"

  # Idempotency: a previous teardown that was Ctrl-C'd leaves the IM
  # deployment in DELETING. We must NOT just return — main() would then
  # submit the infra delete immediately, racing the still-running
  # platforma delete and triggering the certmap-in-use race that
  # null_resource.wait_gateway_gfe_cleanup is meant to prevent. Block
  # until the LRO actually finishes.
  case "${state}" in
    DELETING)
      info "Already DELETING — waiting for server-side completion."
      while :; do
        local s
        s="$(gcloud infra-manager deployments describe "${deployment_name}" \
              --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
              --format='value(state)' 2>/dev/null || echo GONE)"
        case "${s}" in
          DELETED|GONE) info "${deployment_name} deleted."; return 0 ;;
          FAILED)       red "${deployment_name} delete FAILED."; exit 1 ;;
        esac
        sleep 15
      done
      ;;
    DELETED)
      info "Already DELETED."
      return 0
      ;;
  esac

  info "Current state: ${state}. Submitting delete…"
  if [[ "${state}" == "FAILED" ]]; then
    local detail
    detail="$(gcloud infra-manager deployments describe "${deployment_name}" \
      --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
      --format='value(stateDetail)' 2>/dev/null || true)"
    [[ -n "${detail}" ]] && info "State detail: ${detail}"
    if [[ "${STATE_IMPORTED:-}" == "${deployment_name}" ]]; then
      info "This is expected here: after the state import above (lock, import,"
      info "unlock, without a new revision) Infrastructure Manager can show the"
      info "deployment as FAILED. The data is safe: the kept resources are no longer"
      info "in the state (verified above), and the delete works from this state."
    fi
  fi
  echo
  cat <<EOF
  Monitoring URLs (open in browser if this terminal disconnects):
    - Infrastructure Manager:   https://console.cloud.google.com/infra-manager/deployments?project=${PROJECT_ID}
    - Cloud Build (TF destroy): https://console.cloud.google.com/cloud-build/builds;region=${IM_LOCATION}?project=${PROJECT_ID}

  This call blocks for ~10 min on a healthy delete. If Cloud Shell
  disconnects, the destroy continues server-side; re-run this script
  (it's idempotent) or check the URLs above to see the outcome.

EOF
  gcloud infra-manager deployments delete "${deployment_name}" \
    --location="${IM_LOCATION}" \
    --project="${PROJECT_ID}" \
    --delete-policy=delete \
    --quiet
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

main() {
  bold "Platforma on GCP — teardown"
  echo

  resolve_delete_mode "$@"
  if [[ "${DELETE_DATA}" == "true" ]]; then
    red "Mode: DELETE ALL DATA (DELETE_ALL_DATA=true or --delete-all-data)."
  else
    info "Mode: keep the customer data (default). To delete it too: DELETE_ALL_DATA=true or --delete-all-data."
  fi
  echo

  resolve_inputs

  # Two-stage deployment names — must match install.sh's main().
  local infra_deployment="${DEPLOYMENT_NAME}-infra"
  local platforma_deployment="${DEPLOYMENT_NAME}-platforma"

  # Before the prompt and before any change: the keep mode needs more
  # Infrastructure Manager permissions than the delete.
  if [[ "${DELETE_DATA}" != "true" && "${SKIP_PERMISSION_CHECK:-false}" != "true" ]]; then
    check_keep_permissions "${infra_deployment}"
  fi

  cat <<EOF
This will delete:
  - ${platforma_deployment}: Kueue, AppWrapper, the Platforma chart, the Gateway.
  - ${infra_deployment}: the GKE cluster, the node subnet, Cloud NAT, IAM,
    the certificate, the DNS A record.
  - The chart's PVCs in the '${PLATFORMA_NAMESPACE}' namespace and the logs disk.

EOF
  if [[ "${DELETE_DATA}" == "true" ]]; then
    red "It ALSO DELETES the customer data, which cannot be recovered:"
    red "  - the primary GCS bucket (platforma-${CLUSTER_NAME}-*) and its objects,"
    red "  - the Filestore workspace (${CLUSTER_NAME}-workspace) and the VPC network,"
    red "  - the database disk."
  else
    cat <<EOF
It KEEPS the customer data:
  - the primary GCS bucket (platforma-${CLUSTER_NAME}-*) with its objects,
  - the Filestore workspace (${CLUSTER_NAME}-workspace) and the VPC network
    that it is attached to,
  - the database disk.
EOF
  fi
  cat <<EOF
The Cloud DNS managed zone is not managed by the installer and stays.

EOF
  require_phrase "delete ${DEPLOYMENT_NAME} from ${PROJECT_ID}"

  cleanup_pvcs

  # Platforma first — releases the K8s Gateway and lets the GKE Gateway
  # controller clean up its GFE-side resources (target-https-proxy,
  # backend-services, NEGs) before the certmap they reference is destroyed.
  submit_im_delete "${platforma_deployment}"

  if [[ "${DELETE_DATA}" == "true" ]]; then
    # Empty the primary bucket (app already scaled to 0) so the infra destroy's
    # force_destroy=false bucket delete doesn't fail the whole teardown.
    empty_primary_buckets
  else
    # The infra destroy must not delete the data and must not fail on it.
    forget_kept_resources "${infra_deployment}"
  fi

  # Then infra — certmap, cluster, network, GCS, etc. (without the kept ones).
  submit_im_delete "${infra_deployment}"

  if [[ "${DELETE_DATA}" == "true" ]]; then
    # Data that an earlier keep-mode teardown left is in no IM deployment.
    # Stops with exit 1 if something stays.
    delete_leftovers
    bold "Teardown complete: all data is deleted"
  else
    bold "Teardown complete: the customer data is kept"
    echo
    print_kept_summary
  fi
}

main "$@"
