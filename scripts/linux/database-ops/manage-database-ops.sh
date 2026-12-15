#!/usr/bin/env bash

#==============================================================================
# DATABASE OPERATIONS
#==============================================================================

set -euo pipefail

#==============================================================================
# POSITIONAL INPUTS
#==============================================================================

engine="${1:-}"
action="${2:-}"
target="${3:-}"
database="${4:-}"
release="${5:-}"
page="${6:-1}"
confirm="${7:-}"
admin_password="${8:-}"

read_actions='health|connectivity|list-databases|list-users|sizes|connections|table-sizes'
write_actions='create-database|backup-now'
name_pattern='^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$'

#==============================================================================
# INPUT VALIDATION
#==============================================================================

fail() {
  printf 'database_ops_error=%s\n' "$1" >&2
  exit 1
}

[[ "$engine" =~ ^(mariadb|postgres|oci-mysql)$ ]] || fail "unsupported engine"
[[ "$action" =~ ^($read_actions|$write_actions)$ ]] || fail "unsupported action"
[[ "$page" =~ ^[1-9][0-9]?$ ]] || fail "invalid page"
[[ -z "$database" || "$database" =~ ^[A-Za-z][A-Za-z0-9_]{0,62}$ ]] || fail "invalid database name"
[[ -z "$release" || "$release" =~ $name_pattern ]] || fail "invalid release"

if [[ "$engine" == "oci-mysql" ]]; then
  [[ "$target" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,253}[A-Za-z0-9])?$ ]] || fail "invalid database host"
  [[ -n "$admin_password" ]] || fail "administrator password is required for oci-mysql"
  [[ "$action" != "backup-now" ]] || fail "backup-now is only available for in-cluster WordPress MariaDB"
else
  [[ "$target" =~ $name_pattern ]] || fail "invalid namespace"
fi
[[ "$engine" == "oci-mysql" || "$action" != "connectivity" ]] || fail "connectivity is only available for oci-mysql"
[[ "$engine" != "postgres" || "$action" != "backup-now" ]] || fail "backup-now is only available for in-cluster WordPress MariaDB"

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

#==============================================================================
# CHANGE CONFIRMATION
#==============================================================================

if [[ "$action" =~ ^($write_actions)$ ]]; then
  confirmation_scope="$target"
  [[ "$engine" != "oci-mysql" ]] || confirmation_scope="oci-mysql"
  if [[ "$action" == "create-database" ]]; then
    [[ -n "$database" ]] || fail "a database name is required"
    expected_confirmation="$action:$confirmation_scope/$database"
  else
    expected_confirmation="$action:$confirmation_scope"
  fi
  [[ "$confirm" == "$expected_confirmation" ]] || fail "confirmation must equal $expected_confirmation"
fi

#==============================================================================
# SQL STATEMENTS
#==============================================================================

mysql_sql() {
  case "$action" in
    connectivity) printf 'SELECT 1' ;;
    health) printf "SHOW GLOBAL STATUS WHERE Variable_name IN ('Uptime','Threads_connected','Max_used_connections','Questions','Slow_queries','Aborted_connects')" ;;
    list-databases) printf 'SELECT schema_name FROM information_schema.schemata ORDER BY schema_name' ;;
    list-users) printf 'SELECT user, host FROM mysql.user ORDER BY user, host' ;;
    sizes) printf 'SELECT table_schema AS db, ROUND(SUM(data_length+index_length)/1048576,1) AS mb, COUNT(*) AS tables FROM information_schema.tables GROUP BY table_schema ORDER BY mb DESC' ;;
    connections) printf 'SELECT user, COUNT(*) AS connections, MAX(time) AS longest_seconds FROM information_schema.processlist GROUP BY user' ;;
    table-sizes)
      [[ -n "$database" ]] || fail "a database name is required"
      printf "SELECT table_name, ROUND((data_length+index_length)/1048576,2) AS mb, table_rows FROM information_schema.tables WHERE table_schema='%s' ORDER BY (data_length+index_length) DESC LIMIT 25" "$database"
      ;;
    create-database) printf 'CREATE DATABASE IF NOT EXISTS %s%s%s CHARACTER SET utf8mb4' '`' "$database" '`' ;;
  esac
}

postgres_sql() {
  case "$action" in
    health) printf 'SELECT version() AS version, pg_postmaster_start_time() AS started, (SELECT count(*) FROM pg_stat_activity) AS connections' ;;
    list-databases) printf 'SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY datname' ;;
    list-users) printf "SELECT rolname, rolsuper, rolcanlogin FROM pg_roles WHERE rolname !~ '^pg_' ORDER BY rolname" ;;
    sizes) printf 'SELECT datname, pg_size_pretty(pg_database_size(datname)) AS size FROM pg_database WHERE NOT datistemplate ORDER BY pg_database_size(datname) DESC' ;;
    connections) printf 'SELECT usename, count(*) AS connections FROM pg_stat_activity GROUP BY usename ORDER BY connections DESC' ;;
    table-sizes) printf 'SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) AS size FROM pg_statio_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 25' ;;
    create-database) printf 'CREATE DATABASE "%s"' "$database" ;;
  esac
}

#==============================================================================
# ENGINE EXECUTION
#==============================================================================

IFS= read -r -d '' mariadb_remote_script <<'REMOTE' || true
client=$(command -v mariadb || command -v mysql)
exec "$client" -uroot -p"$MARIADB_ROOT_PASSWORD" --batch -e "$0"
REMOTE

IFS= read -r -d '' postgres_remote_script <<'REMOTE' || true
exec psql -U "$POSTGRES_USER" -d "$1" --no-align --field-separator ' | ' -c "$0"
REMOTE

IFS= read -r -d '' mysql_remote_script <<'REMOTE' || true
IFS= read -r MYSQL_PWD
export MYSQL_PWD
exec mysql -h "$1" -u mysqladmin --batch -e "$0"
REMOTE

run_mariadb() {
  "${kubectl_command[@]}" exec --namespace "$target" mariadb-0 -- sh -c \
    "$mariadb_remote_script" "$(mysql_sql)"
}

run_postgres() {
  [[ -n "$release" ]] || fail "the release name is required for postgres"
  [[ -n "$database" && "$action" == "table-sizes" ]] || database="postgres"
  "${kubectl_command[@]}" exec --namespace "$target" "$release-postgres-0" -- sh -c \
    "$postgres_remote_script" "$(postgres_sql)" "$database"
}

check_mysql_port() {
  if timeout 8 bash -c "exec 3<>/dev/tcp/$target/3306" 2>/dev/null; then
    printf 'mysql_tcp=reachable %s:3306\n' "$target"
  else
    printf 'mysql_tcp=unreachable %s:3306 from the K3s host\n' "$target"
    return 1
  fi
}

run_oci_mysql() {
  check_mysql_port || return 1
  [[ "$action" != "connectivity" ]] || return 0
  local client_status=0
  printf '%s\n' "$admin_password" | "${kubectl_command[@]}" run "database-ops-$RANDOM" \
    --namespace default --rm --stdin --restart=Never --image=mysql:8.4 \
    --pod-running-timeout=4m \
    --command -- sh -c "$mysql_remote_script" "$(mysql_sql)" "$target" 2>&1 || client_status=$?
  if (( client_status != 0 )); then
    printf 'mysql_client_exit=%s\n' "$client_status"
    return "$client_status"
  fi
}

run_backup() {
  local job_name
  job_name="backup-now-$(date +%s)"
  "${kubectl_command[@]}" create job "$job_name" --namespace "$target" --from=cronjob/wordpress-backup
  printf 'backup_job=%s\n' "$job_name"
}

run_action() {
  if [[ "$action" == "backup-now" ]]; then
    run_backup
    return
  fi
  case "$engine" in
    mariadb) run_mariadb ;;
    postgres) run_postgres ;;
    oci-mysql) run_oci_mysql ;;
  esac
}

#==============================================================================
# PAGED OUTPUT
#==============================================================================

# OCI Run Command returns about 1,024 characters per execution, so output is
# split on line boundaries into pages that fit and the caller requests one page.
status=0
output=$(run_action 2>&1) || status=$?
printf '%s\n' "$output" | awk -v want="$page" -v label="$engine/$action" -v limit=860 '
  { line = substr($0, 1, 180); len = length(line) + 1
    if (used + len > limit && used > 0) { current++; used = 0 }
    stored[NR] = line; owner[NR] = current + 1; used += len }
  END {
    total = current + 1
    printf "database_ops=%s page=%d/%d\n", label, want, total
    for (i = 1; i <= NR; i++) if (owner[i] == want) print stored[i]
  }'

exit "$status"
