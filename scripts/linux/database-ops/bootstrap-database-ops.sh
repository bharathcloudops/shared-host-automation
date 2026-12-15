#!/usr/bin/env bash

#==============================================================================
# VERSIONED DATABASE OPERATIONS BOOTSTRAP
#==============================================================================

set -euo pipefail

automation_repository="${1:-}"
automation_ref="${2:-}"
shift 2 || true

if [[ ! "$automation_repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || \
  [[ ! "$automation_ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'A valid automation repository and release are required.\n' >&2
  exit 1
fi

temporary_root=$(mktemp -d)
trap 'rm -rf "$temporary_root"' EXIT
curl --proto '=https' --tlsv1.2 --fail --location --silent --show-error \
  "https://github.com/$automation_repository/archive/refs/tags/$automation_ref.tar.gz" \
  --output "$temporary_root/source.tar.gz"
mkdir "$temporary_root/source"
tar --extract --gzip --file "$temporary_root/source.tar.gz" \
  --directory "$temporary_root/source" --strip-components=1

sudo -n bash "$temporary_root/source/scripts/linux/database-ops/manage-database-ops.sh" "$@"
