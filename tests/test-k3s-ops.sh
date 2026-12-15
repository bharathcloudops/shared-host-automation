#!/usr/bin/env bash

#==============================================================================
# K3S OPERATIONS SCRIPT TEST
#==============================================================================

set -euo pipefail

repository_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
manager="$repository_root/scripts/linux/k3s-ops/manage-k3s-ops.sh"
temporary_root=$(mktemp -d)
trap 'rm -rf "$temporary_root"' EXIT
mkdir -p "$temporary_root/bin"

#==============================================================================
# KUBECTL TEST DOUBLE
#==============================================================================

cat > "$temporary_root/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "get" && "$2" == "pods" ]]; then
  for index in $(seq 1 60); do
    printf 'app-%s   app-%s-abcdef   true   Running   0\n' "$index" "$index"
  done
elif [[ "$1" == "rollout" || "$1" == "scale" || "$1" == "delete" ]]; then
  printf 'mock %s\n' "$*"
else
  printf 'mock %s\n' "$*"
fi
MOCK
cat > "$temporary_root/bin/helm" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == list ]]; then printf 'wordpress\n'; fi
printf 'helm %s\n' "$*" >&2
MOCK
chmod +x "$temporary_root/bin/kubectl" "$temporary_root/bin/helm"
export PATH="$temporary_root/bin:$PATH"

#==============================================================================
# ASSERTIONS
#==============================================================================

page_one=$(bash "$manager" pods all '' '' 1)
page_two=$(bash "$manager" pods all '' '' 2)
head -n 1 <<< "$page_one" | grep -Eq '^k3s_ops=pods page=1/[0-9]+$'
head -n 1 <<< "$page_two" | grep -Eq '^k3s_ops=pods page=2/[0-9]+$'
if (( ${#page_one} > 1000 || ${#page_two} > 1000 )); then
  printf 'Pages must stay under the OCI output limit.\n' >&2
  exit 1
fi
if [[ "$page_one" == "$page_two" ]]; then
  printf 'Pages must differ.\n' >&2
  exit 1
fi

if bash "$manager" restart vrelton vrelton '' 1 wrong 2>/dev/null; then
  printf 'A change without confirmation must fail.\n' >&2
  exit 1
fi
bash "$manager" restart vrelton vrelton '' 1 restart:vrelton/vrelton | grep -q 'mock rollout'

if bash "$manager" restart kube-system coredns '' 1 restart:kube-system/coredns 2>/dev/null; then
  printf 'kube-system must be protected.\n' >&2
  exit 1
fi
if bash "$manager" 'get;pods' 2>/dev/null; then
  printf 'Unsupported actions must fail.\n' >&2
  exit 1
fi
if bash "$manager" pods '../x' 2>/dev/null; then
  printf 'Invalid namespaces must fail.\n' >&2
  exit 1
fi
if bash "$manager" scale vrelton vrelton 9 1 scale:vrelton/vrelton 2>/dev/null; then
  printf 'Replica counts above five must fail.\n' >&2
  exit 1
fi

decommission_output=$(bash "$manager" decommission ignitox ignitox '' 1 decommission:ignitox/ignitox)
grep -q 'decommissioned namespace=ignitox' <<< "$decommission_output"
for protected in vrelton default kube-public; do
  if bash "$manager" decommission "$protected" "$protected" '' 1 "decommission:$protected/$protected" 2>/dev/null; then
    printf 'Protected namespace %s must not be decommissioned.\n' "$protected" >&2
    exit 1
  fi
done
if bash "$manager" decommission ignitox other '' 1 decommission:ignitox/other 2>/dev/null; then
  printf 'The name must equal the namespace.\n' >&2
  exit 1
fi

printf 'K3s operations test passed.\n'
