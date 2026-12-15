#!/usr/bin/env bash

#==============================================================================
# DATABASE OPERATIONS SCRIPT TEST
#==============================================================================

set -euo pipefail

repository_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
manager="$repository_root/scripts/linux/database-ops/manage-database-ops.sh"
temporary_root=$(mktemp -d)
trap 'rm -rf "$temporary_root"' EXIT
mkdir -p "$temporary_root/bin"

#==============================================================================
# KUBECTL TEST DOUBLE
#==============================================================================

cat > "$temporary_root/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$KUBECTL_LOG"
printf 'db_one\ndb_two\n'
MOCK
printf '#!/usr/bin/env bash\nexit 0\n' > "$temporary_root/bin/timeout"
chmod +x "$temporary_root/bin/kubectl" "$temporary_root/bin/timeout"
export PATH="$temporary_root/bin:$PATH"
export KUBECTL_LOG="$temporary_root/kubectl.log"

#==============================================================================
# ASSERTIONS
#==============================================================================

output=$(bash "$manager" mariadb list-databases ignitox '' '' 1)
head -n 1 <<< "$output" | grep -Eq '^database_ops=mariadb/list-databases page=1/1$'
grep -q 'db_one' <<< "$output"
grep -q 'exec --namespace ignitox mariadb-0' "$KUBECTL_LOG"

if bash "$manager" mariadb create-database ignitox shop '' 1 wrong 2>/dev/null; then
  printf 'A change without confirmation must fail.\n' >&2
  exit 1
fi
bash "$manager" mariadb create-database ignitox shop '' 1 create-database:ignitox/shop >/dev/null
if bash "$manager" mariadb table-sizes ignitox 'x;drop' '' 1 2>/dev/null; then
  printf 'Invalid database names must fail.\n' >&2
  exit 1
fi
if bash "$manager" postgres backup-now ignitox '' '' 1 backup-now:ignitox 2>/dev/null; then
  printf 'backup-now must be limited to WordPress MariaDB.\n' >&2
  exit 1
fi
if bash "$manager" oci-mysql health 10.10.20.5 2>/dev/null; then
  printf 'The retired oci-mysql engine must be rejected.\n' >&2
  exit 1
fi
if bash "$manager" mongodb health ignitox 2>/dev/null; then
  printf 'Unsupported engines must fail.\n' >&2
  exit 1
fi

printf 'Database operations test passed.\n'
