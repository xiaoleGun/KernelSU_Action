#!/usr/bin/env bash
# Run the complete KernelSU Action pipeline locally or inside Docker.
#
# Usage:
#   bash scripts/run-local.sh [config.env] [--dry-run] [--workspace DIR]

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
. "${REPO_ROOT}/scripts/lib.sh"

CONFIG_ARG=""
DRY_RUN_FLAG=""
WORKSPACE_ARG=""

while [ "$#" -gt 0 ]; do
	case "$1" in
		--dry-run)
			DRY_RUN_FLAG="true"
			shift ;;
		--workspace)
			WORKSPACE_ARG=${2:?--workspace requires a directory}
			shift 2 ;;
		-h|--help)
			cat <<EOF
Usage: $(basename "$0") [config_file] [--dry-run] [--workspace DIR]

Runs the full KernelSU Action build locally without GitHub Actions.
Defaults to config.env and <repo>/kernel_workspace.
EOF
			exit 0 ;;
		*)
			if [ -z "$CONFIG_ARG" ]; then
				CONFIG_ARG=$1
			else
				die "unexpected argument '$1'"
			fi
			shift ;;
	esac
done

export CONFIG_ENV="${CONFIG_ARG:-${CONFIG_ENV:-${REPO_ROOT}/config.env}}"
export WORKSPACE="${WORKSPACE_ARG:-${WORKSPACE:-${REPO_ROOT}/kernel_workspace}}"
export LOCAL_ENV_FILE="${WORKSPACE}/.local.env"
[ -n "$DRY_RUN_FLAG" ] && export IN_DRY_RUN="$DRY_RUN_FLAG"

mkdir -p "$WORKSPACE"
: >"$LOCAL_ENV_FILE"

_sync_env() {
	# shellcheck disable=SC1090
	[ -f "$LOCAL_ENV_FILE" ] && . "$LOCAL_ENV_FILE"
}

bash "${REPO_ROOT}/scripts/config.sh"
_sync_env

bash "${REPO_ROOT}/scripts/toolchain.sh"
_sync_env

bash "${REPO_ROOT}/scripts/source.sh"
_sync_env

if [ "${KSU_VARIANT:-none}" != "none" ]; then
	bash "${REPO_ROOT}/scripts/kernelsu.sh"
	_sync_env
fi

bash "${REPO_ROOT}/scripts/patches.sh" all
_sync_env

bash "${REPO_ROOT}/scripts/build.sh" all
_sync_env

if ! is_true "${DRY_RUN:-false}"; then
	bash "${REPO_ROOT}/scripts/package.sh" all
	_sync_env
	bash "${REPO_ROOT}/scripts/notify.sh" || true
fi

ok "local run completed (workspace: ${WORKSPACE})"
