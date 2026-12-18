#!/usr/bin/env bash

#==============================================================================
# SHARED WEB SERVICE DEPLOYMENT ON K3S
#==============================================================================

set -euo pipefail
set +x
umask 077

#==============================================================================
# DEPLOYMENT INPUTS
#==============================================================================

mode="${1:-}"
release="${2:-}"
image="${3:-}"
hostname="${4:-}"
chart_repository="${5:-}"
chart_version="${6:-}"
chart_sha256="${7:-}"
port="${8:-}"
readiness_path="${9:-}"
run_as_user="${10:-}"
site_url="${11:-}"
data_volume_size="${12:-}"
registry_credentials="${13:-}"
runtime_secrets="${14:-}"

#==============================================================================
# FAIL CLOSED INPUT VALIDATION
#==============================================================================

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ "$mode" =~ ^(validate|deploy|status)$ ]] || fail 'Mode must be validate, deploy, or status.'
[[ "$release" =~ ^[a-z][a-z0-9-]{1,38}$ ]] || fail 'Invalid release name.'
[[ "$image" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]] || fail 'An immutable GHCR image digest is required.'
[[ "$hostname" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || fail 'Invalid hostname.'
[[ "$chart_repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail 'Invalid chart repository.'
[[ "$chart_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Invalid chart version.'
[[ "$chart_sha256" =~ ^[a-f0-9]{64}$ ]] || fail 'Invalid chart checksum.'
[[ "$port" =~ ^[0-9]{2,5}$ ]] || fail 'Invalid port.'
[[ "$readiness_path" =~ ^/[A-Za-z0-9/_.-]*$ ]] || fail 'Invalid readiness path.'
[[ "$run_as_user" =~ ^[0-9]{3,5}$ ]] || fail 'Invalid user id.'
[[ "$site_url" =~ ^https://[a-z0-9.-]+$ ]] || fail 'Invalid site URL.'
[[ "$data_volume_size" =~ ^([1-9][0-9]{0,2}Gi)?$ ]] || fail 'Invalid data volume size.'
[[ "$EUID" == 0 ]] || fail 'Root is required.'
if [[ -n "$registry_credentials" ]]; then
  jq -e '(.username | type == "string" and length > 0) and (.token | type == "string" and length > 0)' <<< "$registry_credentials" >/dev/null || fail 'Registry credentials must be JSON with username and token.'
fi

if [[ -n "$runtime_secrets" ]]; then
  jq -e 'type == "object" and length > 0 and all(to_entries[]; (.key | test("^[A-Z][A-Z0-9_]{1,63}$")) and (.key != "NEXT_PUBLIC_SITE_URL") and (.value | type == "string" and length > 0))' <<< "$runtime_secrets" >/dev/null || fail 'Runtime secrets must be a JSON object of uppercase names and non-empty string values.'
fi

#==============================================================================
# OPTIONAL RELEASE DATABASE PASSWORD
#==============================================================================

database_password=""
if [[ -n "$runtime_secrets" ]]; then
  database_password=$(jq -r '.POSTGRES_PASSWORD // ""' <<< "$runtime_secrets")
fi
if [[ -n "$database_password" ]]; then
  [[ "$database_password" =~ ^[A-Za-z0-9]{24,128}$ ]] || fail 'POSTGRES_PASSWORD must be 24 to 128 letters or digits.'
  jq -e 'has("DATABASE_URL") | not' <<< "$runtime_secrets" >/dev/null || fail 'DATABASE_URL is generated when POSTGRES_PASSWORD is set.'
fi

#==============================================================================
# CLUSTER TOOLING AND TEMPORARY WORKSPACE
#==============================================================================

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
helm_version=v3.17.3
helm_sha256=7944e3defd386c76fd92d9e6fec5c2d65a323f6fadc19bfb5e704e3eee10348e
postgres_image=docker.io/library/postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325
namespace="$release"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

kubectl() {
  k3s kubectl "$@"
}

if [[ "$mode" == status ]]; then
  kubectl get deployment,statefulset,service,ingress,persistentvolumeclaim,pods --namespace "$namespace"
  exit 0
fi

#==============================================================================
# PINNED HELM CLIENT
#==============================================================================

if ! command -v helm >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    "https://get.helm.sh/helm-$helm_version-linux-arm64.tar.gz" --output "$work/helm.tar.gz"
  printf '%s  %s\n' "$helm_sha256" "$work/helm.tar.gz" | sha256sum --check --status
  tar --extract --gzip --file "$work/helm.tar.gz" --directory "$work" --strip-components=1 linux-arm64/helm
  install --owner root --group root --mode 0755 "$work/helm" /usr/local/bin/helm
fi

#==============================================================================
# OPTIONAL RETAINED DATA VOLUME FOR THE APPLICATION
#==============================================================================

data_volume_arguments=()
if [[ -n "$data_volume_size" ]]; then
  data_volume_arguments=(--set persistence.enabled=true --set persistence.size="$data_volume_size")
fi

#==============================================================================
# OPTIONAL POSTGRESQL WITH A RETAINED VOLUME CLAIM
#==============================================================================

database_arguments=(--set database.enabled=false)
if [[ -n "$database_password" ]]; then
  database_arguments=(--set database.enabled=true --set-string database.image="$postgres_image" \
    --set database.existingSecret="$release-database")
fi

#==============================================================================
# PINNED AND VERIFIED SHARED CHART
#==============================================================================

archive="$work/web-service-$chart_version.tgz"
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 \
  "https://github.com/$chart_repository/releases/download/v$chart_version/web-service-$chart_version.tgz" --output "$archive"
printf '%s  %s\n' "$chart_sha256" "$archive" | sha256sum --check --status

if [[ "$mode" == validate ]]; then
  helm template "$release" "$archive" --namespace "$namespace" \
    --set image="$image" --set runtimeSecret="$release-runtime" "${data_volume_arguments[@]}" \
    "${database_arguments[@]}" >/dev/null
  printf 'web_service=validated\n'
  exit 0
fi

#==============================================================================
# DEDICATED NAMESPACE AND RUNTIME SECRET
#==============================================================================

kubectl create namespace "$namespace" --dry-run=client --output yaml | kubectl apply --filename - >/dev/null
printf 'NEXT_PUBLIC_SITE_URL=%s\n' "$site_url" > "$work/runtime.env"
if [[ -n "$runtime_secrets" ]]; then
  jq -r 'to_entries[] | select(.key != "POSTGRES_PASSWORD") | "\(.key)=\(.value)"' <<< "$runtime_secrets" >> "$work/runtime.env"
fi
if [[ -n "$database_password" ]]; then
  printf 'DATABASE_URL=postgresql://app:%s@%s-postgres:5432/app\n' "$database_password" "$release" >> "$work/runtime.env"
  printf 'POSTGRES_PASSWORD=%s\n' "$database_password" > "$work/database.env"
  kubectl create secret generic "$release-database" --namespace "$namespace" \
    --from-env-file="$work/database.env" --dry-run=client --output yaml | kubectl apply --filename - >/dev/null
fi
runtime_hash=$(sha256sum "$work/runtime.env" | cut -d' ' -f1)
previous_hash=$(kubectl get secret "$release-runtime" --namespace "$namespace" \
  --output jsonpath='{.metadata.annotations.runtime-env-sha256}' 2>/dev/null || true)
previous_image=$(kubectl get deployment "$release" --namespace "$namespace" \
  --output jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
kubectl create secret generic "$release-runtime" --namespace "$namespace" \
  --from-env-file="$work/runtime.env" --dry-run=client --output yaml | kubectl apply --filename - >/dev/null
kubectl annotate secret "$release-runtime" --namespace "$namespace" --overwrite \
  "runtime-env-sha256=$runtime_hash" >/dev/null

#==============================================================================
# PRIVATE REGISTRY PULL SECRET
#==============================================================================

registry_arguments=()
if [[ -n "$registry_credentials" ]]; then
  jq -n --argjson credentials "$registry_credentials" '{auths: {"ghcr.io": {
    username: $credentials.username,
    password: $credentials.token,
    auth: (($credentials.username + ":" + $credentials.token) | @base64)
  }}}' > "$work/dockerconfig.json"
  kubectl create secret generic "$release-registry" --namespace "$namespace" \
    --type kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson="$work/dockerconfig.json" \
    --dry-run=client --output yaml | kubectl apply --filename - >/dev/null
  registry_arguments=(--set registrySecret="$release-registry")
fi

#==============================================================================
# HELM RELEASE AND ROLLOUT VERIFICATION
#==============================================================================

helm upgrade --install "$release" "$archive" --namespace "$namespace" \
  --set image="$image" \
  --set runtimeSecret="$release-runtime" \
  "${registry_arguments[@]}" \
  "${data_volume_arguments[@]}" \
  --set replicas=1 \
  --set port="$port" \
  --set readinessPath="$readiness_path" \
  --set runAsUser="$run_as_user" \
  --set runAsGroup="$run_as_user" \
  "${database_arguments[@]}" \
  --set migration.enabled=false \
  --set ingress.enabled=true \
  --set ingress.hostname="$hostname" \
  --wait --timeout 5m >/dev/null
if [[ "$runtime_hash" != "$previous_hash" && "$previous_image" == "$image" ]]; then
  kubectl rollout restart "deployment/$release" --namespace "$namespace" >/dev/null
fi
kubectl rollout status "deployment/$release" --namespace "$namespace" --timeout 120s >/dev/null

#==============================================================================
# INGRESS PROBE
#==============================================================================

status=000
for _ in 1 2 3 4 5 6 7 8 9 10; do
  status=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 10 \
    --header "Host: $hostname" http://127.0.0.1:80/ || true)
  [[ "$status" == 200 ]] && break
  sleep 3
done
[[ "$status" == 200 ]] || fail "Ingress probe returned $status."
printf 'web_service=ready\n'
