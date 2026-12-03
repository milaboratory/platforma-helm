#!/usr/bin/env bash
# =============================================================================
# Infrastructure Manager state helpers (sourced by install.sh)
# =============================================================================
# im_state_remove removes resources from the Terraform state of an IM
# deployment, without deleting them in the cloud. It is the IM equivalent of
# 'terraform state rm':
#   lock -> export state -> remove -> check -> import state -> unlock -> check.
# The imported state takes effect when the deployment is unlocked.
#
# Needs: gcloud, jq, curl, and the functions bold/info/warn/red of the caller.
# Permissions on the deployment: config.deployments.lock, getLock, getState,
# updateState, unlock (all in roles/config.admin).
# =============================================================================

# http_retry <what> <curl arguments…>
# Runs curl and writes the response body to stdout. Retries on HTTP 429, on
# 5xx and on a failed connection, up to 5 attempts, with backoff 2, 4, 8, 16 s
# (a Retry-After header in seconds, up to 60, is used instead). Other errors,
# and the last failed attempt, return 1 with the status and the body on
# stderr. The curl arguments are not printed.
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

IM_LOCK_DEPLOYMENT=""
IM_LOCK_ID=""

# Unlocks the deployment if the script stops while it holds the lock. A
# locked deployment cannot be changed or deleted.
release_im_lock() {
  if [[ -n "${IM_LOCK_ID}" ]]; then
    gcloud infra-manager deployments unlock "${IM_LOCK_DEPLOYMENT}" \
      --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
      --lock-id="${IM_LOCK_ID}" --quiet >/dev/null 2>&1 \
      || red "Could not unlock ${IM_LOCK_DEPLOYMENT}. Run: gcloud infra-manager deployments unlock ${IM_LOCK_DEPLOYMENT} --location=${IM_LOCATION} --project=${PROJECT_ID} --lock-id=${IM_LOCK_ID}"
    IM_LOCK_ID=""
  fi
  trap - EXIT
}

# lock_deployment <deployment>: takes the IM lock and sets IM_LOCK_ID. It
# never takes over a lock that exists: another run can hold it. A lock left
# by an interrupted run is released by hand (the message says how).
lock_deployment() {
  IM_LOCK_DEPLOYMENT="$1"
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

# valid_state <file>: JSON with the structure of a Terraform state.
valid_state() {
  jq -e '(.version == 4) and (.lineage | type == "string") and (.serial | type == "number")
         and (.resources | type == "array")' "$1" >/dev/null 2>&1
}

# state_count <file> <ids-json>: number of state entries whose
# "<mode>:<type>.<name>" is in the JSON array <ids-json>.
state_count() {
  jq --argjson ids "$2" \
    '[.resources[] | select(((.mode + ":" + .type + "." + .name) as $id | $ids | index($id)))] | length' "$1"
}

# im_state_remove <deployment> <ids-json>
# Removes the state entries named in <ids-json> (for example
# ["managed:kubernetes_secret.license","data:google_secret_manager_secret_version.master_secret"]),
# with all their instances. Checks before the import: valid state, same
# lineage, exactly these entries removed. Checks after the import: the
# exported state no longer has them. On any problem it unlocks, keeps the
# backup and exits 1 before the next IM apply. Idempotent: nothing to remove
# = no change. A missing deployment = no change.
im_state_remove() {
  local deployment_name="$1" ids="$2"

  # A confirmed missing deployment, or one without a successful revision,
  # has no state to change. Any other lookup error stops: the apply would
  # then delete the namespace and the Secrets that are still in the state.
  local revision err
  err="$(mktemp)"
  if ! revision="$(gcloud infra-manager deployments describe "${deployment_name}" \
       --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
       --format='value(latestRevision)' 2>"${err}")"; then
    if grep -qE "NOT_FOUND|was not found|does not exist" "${err}"; then
      rm -f "${err}"
      return 0
    fi
    red "Cannot read IM deployment ${deployment_name}:"
    sed 's/^/  /' "${err}" >&2
    rm -f "${err}"
    red "  → Stopping before the apply. Re-run: bash $0"
    exit 1
  fi
  rm -f "${err}"
  [[ -z "${revision}" ]] && return 0

  bold "Removing secret resources from the Terraform state of ${deployment_name}"
  local workdir
  workdir="$(mktemp -d)"
  lock_deployment "${deployment_name}"
  export_state "${deployment_name}" "${workdir}/state.json"
  cp "${workdir}/state.json" "${workdir}/state.backup.json"

  local stop_msg=""
  if ! valid_state "${workdir}/state.json"; then
    stop_msg="The exported state of ${deployment_name} is not a valid Terraform state."
  fi

  local found=0
  [[ -z "${stop_msg}" ]] && found="$(state_count "${workdir}/state.json" "${ids}")"
  if [[ -z "${stop_msg}" && "${found}" == "0" ]]; then
    info "Nothing to remove (already removed)."
    release_im_lock
    echo
    return 0
  fi

  if [[ -z "${stop_msg}" ]]; then
    jq --argjson ids "${ids}" \
      '.resources |= map(select(((.mode + ":" + .type + "." + .name) as $id | $ids | index($id)) | not))
       | .serial += 1' \
      "${workdir}/state.json" > "${workdir}/state.new.json"
    local old_total new_total left same_lineage
    old_total="$(jq '.resources | length' "${workdir}/state.json")"
    new_total="$(jq '.resources | length' "${workdir}/state.new.json" 2>/dev/null || echo -1)"
    left="$(state_count "${workdir}/state.new.json" "${ids}" 2>/dev/null || echo -1)"
    same_lineage="$(jq -n --slurpfile a "${workdir}/state.json" --slurpfile b "${workdir}/state.new.json" \
      '$a[0].lineage == $b[0].lineage' 2>/dev/null || echo false)"
    if ! valid_state "${workdir}/state.new.json"; then
      stop_msg="The edited state is not a valid Terraform state."
    elif [[ "${left}" != "0" ]]; then
      stop_msg="The edited state still has ${left} of the entries to remove."
    elif (( old_total - new_total != found )); then
      stop_msg="The edit removed $(( old_total - new_total )) entries, expected ${found}."
    elif [[ "${same_lineage}" != "true" ]]; then
      stop_msg="The edited state has another lineage."
    fi
  fi

  if [[ -n "${stop_msg}" ]]; then
    red "${stop_msg}"
    red "  → The state of ${deployment_name} was NOT changed. Backup: ${workdir}/state.backup.json"
    release_im_lock
    exit 1
  fi

  local url
  url="$(gcloud infra-manager deployments import-statefile "${deployment_name}" \
    --location="${IM_LOCATION}" --project="${PROJECT_ID}" \
    --lock-id="${IM_LOCK_ID}" --format='get(signedUri)')"
  http_retry "State upload" -X PUT --upload-file "${workdir}/state.new.json" "${url}" >/dev/null
  release_im_lock

  # The imported state takes effect on unlock. Export it again and check.
  lock_deployment "${deployment_name}"
  export_state "${deployment_name}" "${workdir}/state.check.json"
  release_im_lock
  if ! valid_state "${workdir}/state.check.json" \
     || [[ "$(state_count "${workdir}/state.check.json" "${ids}")" != "0" ]]; then
    red "After the import, the state of ${deployment_name} still has the entries (or cannot be read)."
    red "  → Stopping before the apply: it would delete the namespace and the Secrets."
    red "  → Backup of the original state: ${workdir}/state.backup.json. Re-run: bash $0"
    exit 1
  fi
  info "Removed ${found} entries from the state (verified). Backup: ${workdir}/state.backup.json"
  echo
}
