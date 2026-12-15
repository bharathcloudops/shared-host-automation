#!/usr/bin/env bash

#==============================================================================
# SHARED HOST AUTOMATION VALIDATION
#==============================================================================

#==============================================================================
# SHELL SAFETY
#==============================================================================

set -euo pipefail

#==============================================================================
# REPOSITORY PATHS
#==============================================================================

repository_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
bootstrap_script="$repository_root/scripts/linux/cloudflare/bootstrap-cloudflared.sh"
installer_script="$repository_root/scripts/linux/cloudflare/install-cloudflared.sh"
node_bootstrap_script="$repository_root/scripts/linux/monitoring/bootstrap-node-monitoring.sh"
node_manager_script="$repository_root/scripts/linux/monitoring/manage-node-monitoring.sh"
backup_bootstrap_script="$repository_root/scripts/linux/backup/bootstrap-backups.sh"
backup_manager_script="$repository_root/scripts/linux/backup/manage-backups.sh"
reboot_verify_script="$repository_root/scripts/linux/maintenance/verify-reboot.sh"
web_service_bootstrap="$repository_root/scripts/linux/web-service/bootstrap-web-service.sh"
web_service_deploy="$repository_root/scripts/linux/web-service/deploy-web-service.sh"

#==============================================================================
# REQUIRED FILES
#==============================================================================

for required_file in "$bootstrap_script" "$installer_script" "$node_bootstrap_script" "$node_manager_script" "$backup_bootstrap_script" "$backup_manager_script" "$reboot_verify_script" "$web_service_bootstrap" "$web_service_deploy"; do
  if [[ ! -f "$required_file" ]]; then
    printf 'Missing required file: %s\n' "$required_file" >&2
    exit 1
  fi
done

#==============================================================================
# NODE MONITORING CONTRACT VALIDATION
#==============================================================================

node_arguments=$(jq -cn '[
  "deploy",
  "bharathcloudops/shared-host-automation",
  "v0.3.6",
  "10.10.10.125",
  "10.10.10.3",
  "web-01",
  ["/var/log", "/etc/cloudflared"]
]')
node_argument_line=$(jq -r '[.[] | @sh] | "set -- " + join(" ")' <<< "$node_arguments")
node_rendered_size=$(printf '%s\n%s' "$node_argument_line" "$(cat "$node_bootstrap_script")" | wc -c | tr -d ' ')
if (( node_rendered_size > 4096 )); then
  printf 'Rendered node monitoring bootstrap exceeds the OCI 4096-byte inline limit.\n' >&2
  exit 1
fi

bash "$node_manager_script" validate 10.10.10.125 10.10.10.3 web-01 '["/var/log","/etc/cloudflared"]' >/dev/null
if ! grep -Fq -- '--collector.systemd' "$node_manager_script" || \
  ! grep -Fq -- '--collector.textfile.directory=' "$node_manager_script" || \
  ! grep -Fq -- '--retry-connrefused' "$node_manager_script" || \
  ! grep -Fq 'systemctl start --no-block node-storage-metrics.service' "$node_manager_script" || \
  ! grep -Fq 'iptables -A NODE_EXPORTER_METRICS' "$node_manager_script" || \
  ! grep -Fq 'bharath_managed_path_bytes' "$node_manager_script" || \
  ! grep -Fq 'bharath_reboot_required_age_seconds' "$node_manager_script" || \
  ! grep -Fq 'node_monitoring_report=ready' "$node_manager_script"; then
  printf 'Node monitoring must provide private host, storage, service, and report coverage.\n' >&2
  exit 1
fi

#==============================================================================
# HOST BACKUP CONTRACT VALIDATION
#==============================================================================

backup_arguments=$(jq -cn '[
  "deploy",
  "bharathcloudops/shared-host-automation",
  "v0.3.9",
  "k3s",
  "[\"backstage\",\"monitoring\"]",
  ({
    RESTIC_REPOSITORY_BASE: ("s3:https://" + ("a" * 40) + ".compat.objectstorage.ap-hyderabad-1.oraclecloud.com/bharathcloudops-prd-hyd-backups"),
    RESTIC_PASSWORD_BACKSTAGE: ("p" * 32),
    RESTIC_PASSWORD_MONITORING: ("p" * 32),
    AWS_ACCESS_KEY_ID: ("k" * 40),
    AWS_SECRET_ACCESS_KEY: ("s" * 44),
    AWS_DEFAULT_REGION: "ap-hyderabad-1"
  } | tojson)
]')
backup_argument_line=$(jq -r '[.[] | @sh] | "set -- " + join(" ")' <<< "$backup_arguments")
backup_rendered_size=$(printf '%s\n%s' "$backup_argument_line" "$(cat "$backup_bootstrap_script")" | wc -c | tr -d ' ')
if (( backup_rendered_size > 4096 )); then
  printf 'Rendered backup bootstrap exceeds the OCI 4096-byte inline limit.\n' >&2
  exit 1
fi

bash "$backup_manager_script" validate k3s '["backstage","monitoring"]' >/dev/null
if bash "$backup_manager_script" validate k3s '["unknown"]' >/dev/null 2>&1 || \
  ! grep -Fq 'restic_sha256_arm64=' "$backup_manager_script" || \
  ! grep -Fq 'sha256sum' "$backup_manager_script" || \
  ! grep -Fq 'tail -n 10' "$backup_manager_script" || \
  ! grep -Fq 'PostgreSQL database cluster dump complete' "$backup_manager_script" || \
  ! grep -Fq 'pg_dumpall --username backstage' "$backup_manager_script" || \
  ! grep -Fq 'backup_failed=' "$backup_manager_script" || \
  ! grep -Fq 'bharath_backup_last_success_timestamp_seconds' "$backup_manager_script" || \
  ! grep -Fq 'backup_restore_test=ready' "$backup_manager_script" || \
  grep -Fq 'RESTIC_PASSWORD=' "$backup_manager_script"; then
  printf 'Host backups must verify downloads, dump integrity, metrics, restores, and keep passwords in root-only files.\n' >&2
  exit 1
fi

#==============================================================================
# POST-REBOOT VERIFICATION CONTRACT VALIDATION
#==============================================================================

reboot_argument_line=$(jq -r '[.[] | @sh] | "set -- " + join(" ")' <<< '["k3s"]')
reboot_rendered_size=$(printf '%s\n%s' "$reboot_argument_line" "$(cat "$reboot_verify_script")" | wc -c | tr -d ' ')
if (( reboot_rendered_size > 4096 )); then
  printf 'Rendered post-reboot verification exceeds the OCI 4096-byte inline limit.\n' >&2
  exit 1
fi
if bash "$reboot_verify_script" unknown >/dev/null 2>&1 || \
  ! grep -Fq 'reboot_verify=ready' "$reboot_verify_script" || \
  ! grep -Fq '/var/run/reboot-required' "$reboot_verify_script" || \
  ! grep -Fq 'uptime_seconds < 1800' "$reboot_verify_script" || \
  ! grep -Fq 'reboot_workloads_restarted' "$reboot_verify_script"; then
  printf 'Post-reboot verification must reject unknown hosts and check uptime, kernel, and pending reboot state.\n' >&2
  exit 1
fi

#==============================================================================
# OCI BOOTSTRAP PAYLOAD VALIDATION
#==============================================================================

sample_arguments=$(jq -cn '[
  "bharathadigopula/shared-host-automation",
  "v0.3.4",
  "10.10.10.125",
  "10.10.10.34",
  ("A" * 255)
]')
argument_line=$(jq -r '[.[] | @sh] | "set -- " + join(" ")' <<< "$sample_arguments")
rendered_size=$(printf '%s\n%s' "$argument_line" "$(cat "$bootstrap_script")" | wc -c | tr -d ' ')
if (( rendered_size > 4096 )); then
  printf 'Rendered cloudflared bootstrap exceeds the OCI 4096-byte inline limit.\n' >&2
  exit 1
fi

#==============================================================================
# CLOUDFLARED SECRET HANDLING VALIDATION
#==============================================================================

if ! grep -Fq -- '--token-file /etc/cloudflared/tunnel.token' "$installer_script" || \
  grep -Fq -- "--token \${TUNNEL_TOKEN}" "$installer_script" || \
  ! grep -Fq 'cloudflared.sha256' "$installer_script" || \
  ! grep -Fq "printf 'cloudflare_tunnel=unchanged" "$installer_script"; then
  printf 'Cloudflared must use its root-only token file.\n' >&2
  exit 1
fi

if ! grep -Fq 'cmp --silent' "$repository_root/scripts/linux/network/configure-secondary-ip.sh" || \
  ! grep -Fq 'configuration=unchanged' "$repository_root/scripts/linux/network/configure-secondary-ip.sh" || \
  ! grep -Fq 'oracle_cloud_agent=unchanged' "$repository_root/scripts/linux/oci/bootstrap-oracle-cloud-agent.sh"; then
  printf 'Host networking and OCI agent configuration must skip unchanged healthy state.\n' >&2
  exit 1
fi

#==============================================================================
# PRIVATE METRICS FIREWALL VALIDATION
#==============================================================================

if ! grep -Fq 'iptables -A CLOUDFLARED_METRICS' "$installer_script" || \
  ! grep -Fq 'cloudflared-metrics-firewall.service' "$installer_script"; then
  printf 'Cloudflared metrics must use a source-restricted firewall rule.\n' >&2
  exit 1
fi

#==============================================================================
# WEB SERVICE SCRIPT VALIDATION
#==============================================================================

bash -n "$web_service_bootstrap"
bash -n "$web_service_deploy"
if (( $(wc -c < "$web_service_bootstrap") > 3072 )); then
  printf 'Web service bootstrap exceeds the OCI inline command budget.\n' >&2
  exit 1
fi

#==============================================================================
# K3S AND DATABASE OPERATIONS CONTRACT VALIDATION
#==============================================================================

for operations_area in k3s-ops database-ops; do
  for operations_script in "$repository_root/scripts/linux/$operations_area"/*.sh; do
    bash -n "$operations_script"
  done
done
operations_arguments=$(jq -cn '["bharathcloudops/shared-host-automation","v0.3.22","describe","ignitox","wordpress-0","pod","1","describe:ignitox/wordpress-0"]')
for operations_area in k3s-ops database-ops; do
  operations_argument_line=$(jq -r '[.[] | @sh] | "set -- " + join(" ")' <<< "$operations_arguments")
  operations_rendered_size=$(printf '%s\n%s' "$operations_argument_line" "$(cat "$repository_root/scripts/linux/$operations_area/bootstrap-$operations_area.sh")" | wc -c | tr -d ' ')
  if (( operations_rendered_size > 4096 )); then
    printf 'Rendered %s bootstrap exceeds the OCI 4096-byte inline limit.\n' "$operations_area" >&2
    exit 1
  fi
done
bash "$repository_root/tests/test-k3s-ops.sh" >/dev/null
bash "$repository_root/tests/test-database-ops.sh" >/dev/null

#==============================================================================
# VALIDATION RESULT
#==============================================================================

printf 'host_automation_validation=ready\n'
