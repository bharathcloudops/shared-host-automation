#!/usr/bin/env bash

#==============================================================================
# K3S CLUSTER OPERATIONS
#==============================================================================

set -euo pipefail

#==============================================================================
# POSITIONAL INPUTS
#==============================================================================

action="${1:-}"
namespace="${2:-}"
name="${3:-}"
extra="${4:-}"
page="${5:-1}"
confirm="${6:-}"

read_actions='overview|nodes|namespaces|capacity|top|pods|deployments|services|ingress|events|pvc|secret-names|describe|logs|helm-list|helm-status'
write_actions='restart|scale|rollback|delete-pod|decommission'
name_pattern='^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$'

#==============================================================================
# INPUT VALIDATION
#==============================================================================

fail() {
  printf 'k3s_ops_error=%s\n' "$1" >&2
  exit 1
}

[[ "$action" =~ ^($read_actions|$write_actions)$ ]] || fail "unsupported action"
[[ -z "$namespace" || "$namespace" == "all" || "$namespace" =~ $name_pattern ]] || fail "invalid namespace"
[[ -z "$name" || "$name" =~ $name_pattern ]] || fail "invalid name"
[[ -z "$extra" || "$extra" =~ ^[A-Za-z0-9._-]{1,63}$ ]] || fail "invalid extra value"
[[ "$page" =~ ^[1-9][0-9]?$ ]] || fail "invalid page"

for required_command in awk jq; do
  command -v "$required_command" >/dev/null 2>&1 || fail "$required_command is required"
done

if command -v kubectl >/dev/null 2>&1; then
  kubectl_command=(kubectl)
elif command -v k3s >/dev/null 2>&1; then
  kubectl_command=(k3s kubectl)
else
  fail "kubectl is not installed"
fi
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

kubectl_run() {
  "${kubectl_command[@]}" "$@"
}

namespace_flags=(--all-namespaces)
if [[ -n "$namespace" && "$namespace" != "all" ]]; then
  namespace_flags=(--namespace "$namespace")
fi

require_namespace() {
  [[ -n "$namespace" && "$namespace" != "all" ]] || fail "a namespace is required for $action"
}

require_name() {
  [[ -n "$name" ]] || fail "a name is required for $action"
}

#==============================================================================
# CHANGE CONFIRMATION
#==============================================================================

if [[ "$action" =~ ^($write_actions)$ ]]; then
  require_namespace
  require_name
  [[ "$namespace" != "kube-system" ]] || fail "kube-system cannot be changed"
  if [[ "$action" == "decommission" ]]; then
    [[ "$name" == "$namespace" ]] || fail "the name must equal the namespace for decommission"
    [[ ! "$namespace" =~ ^(default|kube-.*|vrelton)$ ]] || fail "$namespace is protected from decommission"
  fi
  expected_confirmation="$action:$namespace/$name"
  [[ "$confirm" == "$expected_confirmation" ]] || fail "confirmation must equal $expected_confirmation"
fi

#==============================================================================
# NAMESPACE DECOMMISSION
#==============================================================================

decommission_namespace() {
  local release volume
  local releases=0
  local -a volumes=()

  kubectl_run get namespace "$namespace" >/dev/null 2>&1 || fail "namespace $namespace was not found"

  while IFS= read -r release; do
    [[ -n "$release" ]] || continue
    helm uninstall "$release" --namespace "$namespace" --wait --timeout 120s
    releases=$((releases + 1))
  done < <(helm list --namespace "$namespace" --short)

  while IFS= read -r volume; do
    [[ -n "$volume" ]] && volumes+=("$volume")
  done < <(kubectl_run get pvc --namespace "$namespace" -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}')

  for volume in ${volumes[@]+"${volumes[@]}"}; do
    kubectl_run patch pv "$volume" --type merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
  done

  kubectl_run delete namespace "$namespace" --wait=true --timeout=240s

  for volume in ${volumes[@]+"${volumes[@]}"}; do
    kubectl_run delete pv "$volume" --ignore-not-found --wait=true --timeout=120s
  done

  printf 'decommissioned namespace=%s releases=%s volumes=%s\n' "$namespace" "$releases" "${#volumes[@]}"
  printf 'remaining_storage_directories=%s\n' \
    "$(find /var/lib/rancher/k3s/storage -maxdepth 1 -name "*_${namespace}_*" 2>/dev/null | wc -l | tr -d ' ')"
}

#==============================================================================
# READ ACTIONS
#==============================================================================

run_action() {
  case "$action" in
    overview)
      kubectl_run get nodes --no-headers
      printf '\n'
      kubectl_run top nodes --no-headers 2>&1 || true
      printf '\n'
      kubectl_run get pods --all-namespaces --no-headers \
        --field-selector=status.phase!=Running,status.phase!=Succeeded 2>&1 || true
      printf 'namespaces: %s\n' "$(kubectl_run get namespaces --no-headers | awk '{print $1}' | paste -sd, -)"
      ;;
    nodes)
      kubectl_run get nodes -o custom-columns='NAME:.metadata.name,STATUS:.status.conditions[-1].type,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory,VERSION:.status.nodeInfo.kubeletVersion'
      ;;
    namespaces)
      kubectl_run get namespaces --no-headers -o custom-columns='NAME:.metadata.name,STATUS:.status.phase,AGE:.metadata.creationTimestamp'
      ;;
    capacity)
      kubectl_run get nodes -o json | jq -r '.items[] | "node \(.metadata.name) allocatable cpu=\(.status.allocatable.cpu) mem=\(.status.allocatable.memory)"'
      kubectl_run get pods --all-namespaces -o json | jq -r '
        def mem: if . == null then 0
          elif test("Gi$") then (.[:-2] | tonumber * 1024)
          elif test("Mi$") then (.[:-2] | tonumber)
          elif test("Ki$") then (.[:-2] | tonumber / 1024)
          else 0 end;
        def cpu: if . == null then 0
          elif test("m$") then (.[:-1] | tonumber)
          else (tonumber * 1000) end;
        [.items[] | select(.status.phase == "Running") | {ns: .metadata.namespace,
          cpu: ([.spec.containers[].resources.requests.cpu | cpu] | add // 0),
          mem: ([.spec.containers[].resources.requests.memory | mem] | add // 0)}]
        | group_by(.ns) | map({ns: .[0].ns, pods: length, cpu: (map(.cpu) | add), mem: (map(.mem) | add)})
        | .[] | "ns \(.ns) pods=\(.pods) req_cpu=\(.cpu)m req_mem=\(.mem | floor)Mi"'
      ;;
    top)
      kubectl_run top pods "${namespace_flags[@]}" --no-headers --sort-by=memory 2>&1
      ;;
    pods)
      kubectl_run get pods "${namespace_flags[@]}" --no-headers \
        -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,READY:.status.containerStatuses[*].ready,STATUS:.status.phase,RESTARTS:.status.containerStatuses[0].restartCount'
      ;;
    deployments)
      kubectl_run get deployments,statefulsets "${namespace_flags[@]}" --no-headers
      ;;
    services)
      kubectl_run get services "${namespace_flags[@]}" --no-headers
      ;;
    ingress)
      kubectl_run get ingress "${namespace_flags[@]}" --no-headers 2>&1
      ;;
    events)
      kubectl_run get events "${namespace_flags[@]}" --field-selector type=Warning \
        --sort-by=.lastTimestamp --no-headers \
        -o custom-columns='NS:.metadata.namespace,REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message' 2>&1 | tail -n 40
      ;;
    pvc)
      kubectl_run get pvc "${namespace_flags[@]}" --no-headers
      ;;
    secret-names)
      require_namespace
      kubectl_run get secrets --namespace "$namespace" --no-headers -o custom-columns='NAME:.metadata.name,TYPE:.type'
      ;;
    describe)
      require_namespace
      require_name
      [[ "$extra" =~ ^(pod|deployment|statefulset|service|ingress|pvc|job|cronjob)$ ]] || fail "describe needs a kind in the extra input"
      kubectl_run describe "$extra" "$name" --namespace "$namespace"
      ;;
    logs)
      require_namespace
      require_name
      kubectl_run logs "$name" --namespace "$namespace" --tail=60 --all-containers=true 2>&1
      ;;
    helm-list)
      helm list --all-namespaces --short 2>&1 | head -n 60
      helm list --all-namespaces -o json 2>/dev/null | jq -r '.[] | "\(.namespace)/\(.name) \(.status) rev=\(.revision) \(.chart)"'
      ;;
    helm-status)
      require_namespace
      require_name
      helm status "$name" --namespace "$namespace" 2>&1
      ;;
    restart)
      kubectl_run rollout restart "deployment/$name" --namespace "$namespace"
      kubectl_run rollout status "deployment/$name" --namespace "$namespace" --timeout=120s
      ;;
    scale)
      [[ "$extra" =~ ^[0-5]$ ]] || fail "replicas must be 0 to 5 in the extra input"
      kubectl_run scale "deployment/$name" --namespace "$namespace" --replicas="$extra"
      ;;
    rollback)
      [[ "$extra" =~ ^[0-9]{1,3}$ ]] || fail "revision must be a number in the extra input, 0 means previous"
      helm rollback "$name" "$extra" --namespace "$namespace" --wait --timeout 120s
      ;;
    delete-pod)
      kubectl_run delete pod "$name" --namespace "$namespace" --wait=false
      ;;
    decommission)
      decommission_namespace
      ;;
  esac
}

#==============================================================================
# PAGED OUTPUT
#==============================================================================

# OCI Run Command returns about 1,024 characters per execution, so output is
# split on line boundaries into pages that fit and the caller requests one page.
status=0
output=$(run_action 2>&1) || status=$?
printf '%s\n' "$output" | awk -v want="$page" -v action="$action" -v limit=860 '
  { line = substr($0, 1, 180); len = length(line) + 1
    if (used + len > limit && used > 0) { current++; used = 0 }
    stored[NR] = line; owner[NR] = current + 1; used += len }
  END {
    total = current + 1
    printf "k3s_ops=%s page=%d/%d\n", action, want, total
    for (i = 1; i <= NR; i++) if (owner[i] == want) print stored[i]
  }'

exit "$status"
