#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   ./deploy.sh --stack "<STACK_NAME>" --url "<PORTAINER_URL>" --token "<API_TOKEN>" --env "<ENVIRONMENT_NAME>"
#
# Short options:
#   -s, --stack       Docker Swarm stack name (com.docker.stack.namespace)
#   -u, --url         Portainer base URL (e.g. https://portainer.example.com)
#   -t, --token       Portainer API token (X-API-Key)
#   -e, --env         Portainer Environment name (to resolve endpointId)
#   -h, --help        Show this help and exit
#   -ss, --services   Space-separated list of service names to update (optional)
#
# Example:
#   ./deploy.sh --stack "$STACK_NAME" --url "$PORTAINER_URL" --token "$PORTAINER_API_TOKEN" --env "$PORTAINER_ENVIRONMENT_NAME"
#
# Requirements:
#   - Requires: curl and jq.
#   - Optional: set PORTAINER_INSECURE=1 to skip TLS certificate verification.
#   - Optional: set DEPLOY_WAIT_TIMEOUT_SECONDS (default: 600) and
#               DEPLOY_WAIT_INTERVAL_SECONDS (default: 5) to control rollout waiting.
#   - Optional: set DEPLOY_BATCH_SIZE (default: 1) to trigger multiple service updates
#               before waiting for rollout completion.
#
# Behavior:
#   - Resolves endpointId by ENVIRONMENT_NAME (Portainer "Environment" name).
#   - Lists services in the stack (Docker Swarm) via Portainer Docker proxy.
#   - For each service: normalizes ContainerSpec.Image back to tag form (drops pinned digest),
#     increments Spec.TaskTemplate.ForceUpdate and POSTs /update with proper version.
#   - This forces Swarm to resolve the current digest for the tag instead of only restarting old tasks.
#   - Waits for each service rollout and fails on timeout, pause, or rollback states.

STACK_NAME=""
PORTAINER_URL=""
API_TOKEN=""
ENVIRONMENT_NAME=""
SERVICES=()
DEPLOY_WAIT_TIMEOUT_SECONDS="${DEPLOY_WAIT_TIMEOUT_SECONDS:-600}"
DEPLOY_WAIT_INTERVAL_SECONDS="${DEPLOY_WAIT_INTERVAL_SECONDS:-5}"
DEPLOY_BATCH_SIZE="${DEPLOY_BATCH_SIZE:-1}"

print_usage() {
  echo "Usage: $0 --stack <STACK_NAME> --url <PORTAINER_URL> --token <API_TOKEN> --env <ENVIRONMENT_NAME> [--services <NAME...>]" >&2
  echo "" >&2
  echo "Options:" >&2
  echo "  -s, --stack   Docker Swarm stack name" >&2
  echo "  -u, --url     Portainer base URL" >&2
  echo "  -t, --token   Portainer API token" >&2
  echo "  -e, --env     Portainer Environment name" >&2
  echo "  -h, --help    Show this help and exit" >&2
  echo "  -ss, --services  Space-separated service names to update (optional)" >&2
  echo "                   Matches exact name or '<stack>_<name>'" >&2
  echo "" >&2
  echo "Note: set PORTAINER_INSECURE=1 to skip TLS certificate verification." >&2
}

# Parse named arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--stack)
      [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for $1" >&2; print_usage; exit 1; }
      STACK_NAME="$2"; shift 2 ;;
    -u|--url)
      [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for $1" >&2; print_usage; exit 1; }
      PORTAINER_URL="$2"; shift 2 ;;
    -t|--token)
      [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for $1" >&2; print_usage; exit 1; }
      API_TOKEN="$2"; shift 2 ;;
    -e|--env)
      [[ $# -ge 2 ]] || { echo "[ERROR] Missing value for $1" >&2; print_usage; exit 1; }
      ENVIRONMENT_NAME="$2"; shift 2 ;;
    -ss|--services)
      shift
      if [[ $# -eq 0 || "$1" == -* ]]; then
        echo "[ERROR] Missing one or more service names after --services" >&2
        print_usage; exit 1
      fi
      while [[ $# -gt 0 && "$1" != -* ]]; do
        SERVICES+=("$1"); shift
      done ;;
    -h|--help)
      print_usage; exit 0 ;;
    --)
      shift; break ;;
    *)
      echo "[ERROR] Unknown option: $1" >&2
      print_usage
      exit 1 ;;
  esac
done

# Validate required parameters
missing=()
[[ -z "$STACK_NAME" ]] && missing+=("--stack")
[[ -z "$PORTAINER_URL" ]] && missing+=("--url")
[[ -z "$API_TOKEN" ]] && missing+=("--token")
[[ -z "$ENVIRONMENT_NAME" ]] && missing+=("--env")

if [[ ${#missing[@]} -gt 0 ]]; then
  echo "[ERROR] Missing required option(s): ${missing[*]}" >&2
  print_usage
  exit 1
fi

if ! [[ "$DEPLOY_BATCH_SIZE" =~ ^[1-9][0-9]*$ ]]; then
  echo "[ERROR] DEPLOY_BATCH_SIZE must be a positive integer, got '$DEPLOY_BATCH_SIZE'" >&2
  exit 1
fi

# Normalize URL (remove trailing slash)
PORTAINER_URL="${PORTAINER_URL%/}"

curl_q() {
  # Quiet curl with error handling, retries, timeouts, and optional insecure TLS
  local curl_opts=(-sS --fail --retry 3 --retry-connrefused --retry-delay 1 --connect-timeout 5 --max-time 30)
  if [[ "${PORTAINER_INSECURE:-0}" == "1" ]]; then
    curl_opts+=( -k )
  fi
  curl "${curl_opts[@]}" -H "X-API-Key: $API_TOKEN" -H "Accept: application/json" "$@"
}

echo "[INFO] Resolving endpointId for environment name: $ENVIRONMENT_NAME"
ENDPOINT_ID="$(
  curl_q "$PORTAINER_URL/api/endpoints" \
  | jq -r --arg name "$ENVIRONMENT_NAME" 'map(select(.Name==$name)) | (.[0].Id // empty)' \
  || true
)"

if [[ -z "$ENDPOINT_ID" ]]; then
  echo "[ERROR] Environment '$ENVIRONMENT_NAME' not found among Portainer endpoints."
  exit 2
fi
echo "[INFO] Resolved endpointId: $ENDPOINT_ID"

echo "[INFO] Fetching services from Docker proxy for endpointId=$ENDPOINT_ID"
filters_param="$(jq -rn --arg stack "$STACK_NAME" '{"label":[("com.docker.stack.namespace="+$stack)]}|@uri')"
services_json="$(
  curl_q "$PORTAINER_URL/api/endpoints/$ENDPOINT_ID/docker/services?filters=$filters_param" 2>/dev/null
)" || {
  echo "[ERROR] Failed to fetch services list from Docker proxy" >&2
  exit 2
}

SERVICE_LINES=()
while IFS=$'\t' read -r sid sname; do
  if [[ -n "$sid" && -n "$sname" ]]; then
    SERVICE_LINES+=("$sid"$'\t'"$sname")
  fi
done < <(printf "%s" "$services_json" | jq -r '.[] | [.ID, .Spec.Name] | @tsv' 2>/dev/null || true)

# If specific services were requested, filter the list
if [[ ${#SERVICES[@]} -gt 0 ]]; then
  echo "[INFO] Filtering to specified services: ${SERVICES[*]}"
  declare -A AVAILABLE_NAMES=()
  # Build availability map
  for line in "${SERVICE_LINES[@]}"; do
    IFS=$'\t' read -r _ sname <<<"$line"
    AVAILABLE_NAMES["$sname"]=1
  done
  # Warn about missing requested services
  for req in "${SERVICES[@]}"; do
    if [[ -z "${AVAILABLE_NAMES[$req]:-}" && -z "${AVAILABLE_NAMES[${STACK_NAME}_$req]:-}" ]]; then
      echo "[WARN] Service '$req' not found in stack '$STACK_NAME'"
    fi
  done
  # Filter to requested
  tmp_lines=()
  for line in "${SERVICE_LINES[@]}"; do
    IFS=$'\t' read -r sid sname <<<"$line"
    for req in "${SERVICES[@]}"; do
      if [[ "$sname" == "$req" || "$sname" == "${STACK_NAME}_$req" ]]; then
        tmp_lines+=("$line")
        break
      fi
    done
  done
  SERVICE_LINES=("${tmp_lines[@]}")
fi

if [[ "${#SERVICE_LINES[@]}" -eq 0 ]]; then
  echo "[WARN] No services found for stack '$STACK_NAME' on endpoint '$ENVIRONMENT_NAME'. Nothing to do."
  exit 0
fi

echo "[INFO] Found ${#SERVICE_LINES[@]} service(s) in stack '$STACK_NAME':"
for line in "${SERVICE_LINES[@]}"; do
  IFS=$'\t' read -r sid sname <<<"$line"
  echo "  - $sname ($sid)"
done

# Function to get full service JSON
get_service() {
  local sid="$1"
  curl_q "$PORTAINER_URL/api/endpoints/$ENDPOINT_ID/docker/services/$sid"
}

wait_for_service_rollout() {
  local sid="$1"
  local sname="$2"
  local started_at
  local now
  local elapsed
  local state
  local message
  local svc_json

  started_at="$(date +%s)"

  while true; do
    svc_json="$(get_service "$sid")" || {
      echo "[ERROR] Failed to fetch rollout status for $sname ($sid)"
      return 1
    }

    state="$(printf "%s" "$svc_json" | jq -r '.UpdateStatus.State // empty' || true)"
    message="$(printf "%s" "$svc_json" | jq -r '.UpdateStatus.Message // empty' || true)"

    case "$state" in
      completed)
        if [[ -n "$message" ]]; then
          echo "[OK] Rollout completed for $sname ($sid): $message"
        else
          echo "[OK] Rollout completed for $sname ($sid)."
        fi
        return 0
        ;;
      paused|rollback_started|rollback_paused|rollback_completed)
        if [[ -n "$message" ]]; then
          echo "[ERROR] Rollout failed for $sname ($sid): state=$state, message=$message"
        else
          echo "[ERROR] Rollout failed for $sname ($sid): state=$state"
        fi
        return 1
        ;;
    esac

    now="$(date +%s)"
    elapsed=$((now - started_at))
    if (( elapsed >= DEPLOY_WAIT_TIMEOUT_SECONDS )); then
      if [[ -n "$state" || -n "$message" ]]; then
        echo "[ERROR] Timed out waiting for rollout of $sname ($sid): state=${state:-unknown}, message=${message:-none}"
      else
        echo "[ERROR] Timed out waiting for rollout of $sname ($sid): no UpdateStatus yet"
      fi
      return 1
    fi

    if [[ -n "$state" ]]; then
      if [[ -n "$message" ]]; then
        echo "[INFO] Waiting for rollout of $sname ($sid): state=$state, message=$message"
      else
        echo "[INFO] Waiting for rollout of $sname ($sid): state=$state"
      fi
    else
      echo "[INFO] Waiting for rollout of $sname ($sid): no UpdateStatus yet"
    fi

    sleep "$DEPLOY_WAIT_INTERVAL_SECONDS"
  done
}

build_update_body() {
  # stdin: full service JSON; stdout: compact Spec JSON with image digest stripped and ForceUpdate incremented
  jq -c '
    .Spec
    | .TaskTemplate.ForceUpdate = ((.TaskTemplate.ForceUpdate // 0) + 1)
    | .TaskTemplate.ContainerSpec.Image |= (
        if type == "string" then
          sub("@sha256:[a-fA-F0-9]{64}$"; "")
        else
          .
        end
      )
  '
}

post_update() {
  local sid="$1"
  local ver="$2"
  local body="$3"
  curl_q -w $'\n%{http_code}' -X POST \
    -H "Content-Type: application/json" \
    --data "$body" \
    "$PORTAINER_URL/api/endpoints/$ENDPOINT_ID/docker/services/$sid/update?version=$ver&registryAuthFrom=spec"
}

failures=0
batch_lines=()

process_batch() {
  local line
  local sid
  local sname
  local svc_json
  local ver
  local body
  local image_ref
  local resp
  local http_code
  local resp_body
  local pending_lines=()

  if [[ ${#batch_lines[@]} -eq 0 ]]; then
    return 0
  fi

  echo "[INFO] Triggering batch of ${#batch_lines[@]} service(s)"

  for line in "${batch_lines[@]}"; do
    IFS=$'\t' read -r sid sname <<<"$line"
    echo "[INFO] Updating service: $sname ($sid)"
    svc_json="$(get_service "$sid")" || { echo "[ERROR] Failed to fetch service $sid"; ((failures++)); continue; }
    ver="$(printf "%s" "$svc_json" | jq -r '.Version.Index // empty' || true)"
    if ! [[ "$ver" =~ ^[0-9]+$ ]]; then
      echo "[ERROR] Bad Version.Index for $sname ($sid): '$ver'"
      ((failures++))
      continue
    fi
    body="$(printf "%s" "$svc_json" | build_update_body || true)"
    if [[ -z "$body" || "$body" == "null" ]]; then
      echo "[ERROR] Failed to build update body for $sname ($sid)"
      ((failures++))
      continue
    fi
    image_ref="$(printf "%s" "$body" | jq -r '.TaskTemplate.ContainerSpec.Image // empty' || true)"
    if [[ -n "$image_ref" ]]; then
      echo "[INFO] Refresh image for $sname: $image_ref"
    fi
    resp="$(post_update "$sid" "$ver" "$body")" || { echo "[ERROR] curl failed for update $sid"; ((failures++)); continue; }
    http_code="$(printf "%s" "$resp" | tail -n1)"
    resp_body="$(printf "%s" "$resp" | sed '$d')"
    if [[ "$http_code" -ge 200 && "$http_code" -lt 300 ]]; then
      echo "[OK] Update triggered for $sname ($sid)."
      pending_lines+=("$line")
    else
      echo "[ERROR] Update failed for $sname ($sid). HTTP $http_code. Response: $resp_body"
      ((failures++))
    fi
  done

  for line in "${pending_lines[@]}"; do
    IFS=$'\t' read -r sid sname <<<"$line"
    if ! wait_for_service_rollout "$sid" "$sname"; then
      ((failures++))
    fi
  done

  batch_lines=()
}

for line in "${SERVICE_LINES[@]}"; do
  batch_lines+=("$line")
  if [[ ${#batch_lines[@]} -ge $DEPLOY_BATCH_SIZE ]]; then
    process_batch
  fi
done

process_batch

if [[ $failures -gt 0 ]]; then
  echo "[DONE] Completed with $failures error(s)."
  exit 3
else
  echo "[DONE] All services update requests sent successfully."
  exit 0
fi
