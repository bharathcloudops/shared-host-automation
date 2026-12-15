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

secret_value='correct-horse-battery'
bash "$manager" oci-mysql sizes 10.10.20.5 '' '' 1 '' "$secret_value" >/dev/null
if grep -q "$secret_value" "$KUBECTL_LOG"; then
  printf 'The administrator password must never appear in kubectl arguments.\n' >&2
  exit 1
fi

if bash "$manager" oci-mysql sizes 10.10.20.5 '' '' 1 '' '' 2>/dev/null; then
  printf 'oci-mysql without a password must fail.\n' >&2
  exit 1
fi
if bash "$manager" mariadb create-database ignitox shop '' 1 wrong 2>/dev/null; then
  printf 'A change without confirmation must fail.\n' >&2
  exit 1
fi
bash "$manager" mariadb create-database ignitox shop '' 1 create-database:ignitox/shop >/dev/null
bash "$manager" oci-mysql create-database 10.10.20.5 shop '' 1 create-database:oci-mysql/shop "$secret_value" >/dev/null
if bash "$manager" mariadb table-sizes ignitox 'x;drop' '' 1 2>/dev/null; then
  printf 'Invalid database names must fail.\n' >&2
  exit 1
fi
if bash "$manager" postgres backup-now ignitox '' '' 1 backup-now:ignitox 2>/dev/null; then
  printf 'backup-now must be limited to WordPress MariaDB.\n' >&2
  exit 1
fi
bash "$manager" oci-mysql connectivity 10.10.20.5 '' '' 1 '' "$secret_value" | grep -q 'mysql_tcp=reachable'
if bash "$manager" mariadb connectivity ignitox 2>/dev/null; then
  printf 'connectivity must be limited to oci-mysql.\n' >&2
  exit 1
fi
if bash "$manager" mongodb health ignitox 2>/dev/null; then
  printf 'Unsupported engines must fail.\n' >&2
  exit 1
fi

printf 'Database operations test passed.\n'
