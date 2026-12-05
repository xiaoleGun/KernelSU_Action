#!/usr/bin/env bash
# Resolve the build configuration, validate it, and export it to later steps.
#
# Resolution order (last wins):
#   1. built-in defaults below
#   2. the config file named by CONFIG_ENV (default: config.env)
#   3. workflow_dispatch / workflow_call inputs, passed in as IN_<KEY> env vars
#
# Parsing is anchored, comment-aware, strips matching outer quotes and inline
# comments, and distinguishes an unset key from an explicitly emptied key (`K=`).

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONFIG_FILE=${CONFIG_ENV:-config.env}

# --------------------------------------------------------------- defaults ---

declare -A DEFAULTS=(
	[KERNEL_SOURCE]=""
	[KERNEL_SOURCE_BRANCH]=""
	[KERNEL_CONFIG]=""
	[KERNEL_IMAGE_NAME]="Image.gz-dtb"
	[ARCH]="arm64"
	[KERNEL_NAME]=""
	[ADD_LOCALVERSION_TO_FILENAME]="false"
	[EXTRA_CMDS]=""
	[CUSTOM_CMDS]=""

	# Toolchain
	[USE_CUSTOM_CLANG]="false"
	[CUSTOM_CLANG_SOURCE]=""
	[CUSTOM_CLANG_BRANCH]=""
	[CLANG_BRANCH]="main-kernel-2025"
	[CLANG_VERSION]="r547379"
	[USE_GCC_COMPILER]="false"
	[USE_LLVM]="false"
	[ENABLE_GCC_ARM64]="false"
	[ENABLE_GCC_ARM32]="false"
	[USE_CUSTOM_GCC_64]="false"
	[CUSTOM_GCC_64_SOURCE]=""
	[CUSTOM_GCC_64_BRANCH]=""
	[CUSTOM_GCC_64_BIN]="aarch64-linux-android-"
	[USE_CUSTOM_GCC_32]="false"
	[CUSTOM_GCC_32_SOURCE]=""
	[CUSTOM_GCC_32_BRANCH]=""
	[CUSTOM_GCC_32_BIN]="arm-linux-androideabi-"

	# KernelSU
	[KSU_VARIANT]="none"
	[KSU_REF]=""
	[KSU_HOOK_MODE]="auto"
	[KSU_EXPECTED_SIZE]=""
	[KSU_EXPECTED_HASH]=""
	[KSU_CUSTOM_REPO]=""
	[KSU_CUSTOM_SETUP_REF]="main"
	[KSU_CUSTOM_DIR]="KernelSU"

	# Patches & Security
	[ENABLE_SUSFS]="false"
	[SUSFS_REPO]="https://gitlab.com/simonpunk/susfs4ksu.git"
	[SUSFS_BRANCH]="auto"
	[SUSFS_DISABLE_LOG]="false"
	[ENABLE_PATH_UMOUNT]="false"
	[ENABLE_HIDE_STUFF]="false"
	[ENABLE_KPM]="false"
	[ENABLE_BBG]="false"
	[BBG_REPO]="https://github.com/vc-teahouse/Baseband-guard.git"
	[BBG_REF]="main"
	[CUSTOM_PATCH_DIR]=""
	[CUSTOM_PATCH_URLS]=""

	# Container & Kernel Features
	[ENABLE_LXC]="false"
	[ENABLE_DOCKER]="false"
	[ENABLE_CONTAINER_CGROUP_PATCH]="true"
	[ENABLE_BBR]="false"
	[ENABLE_ZRAM_OPTIMIZE]="false"

	# Kconfig tweaks
	[ADD_KPROBES_CONFIG]="false"
	[ADD_OVERLAYFS_CONFIG]="false"
	[DISABLE_LTO]="false"
	[LTO_MODE]="default"
	[DISABLE_CC_WERROR]="false"
	[EXTRA_DEFCONFIG]=""

	# Packaging
	[USE_CUSTOM_ANYKERNEL3]="false"
	[CUSTOM_ANYKERNEL3_SOURCE]=""
	[CUSTOM_ANYKERNEL3_BRANCH]=""
	[AK3_MODE]="auto"
	[NEED_DTBO]="false"
	[BUILD_BOOT_IMG]="false"
	[SOURCE_BOOT_IMAGE]=""
	[BOOT_IMG_BACKEND]="auto"
	[MAGISKBOOT_URL]=""

	# Runner & Automation
	[DRY_RUN]="false"
	[ENABLE_CCACHE]="true"
	[ENABLE_TOOLCHAIN_CACHE]="true"
	[REMOVE_UNUSED_PACKAGES]="true"
	[ENABLE_NOTIFICATIONS]="auto"
)

# Legacy spellings that must keep working for existing forks' config.env files.
declare -A ALIASES=(
	[DISABLE-LTO]="DISABLE_LTO"
	[KERNELSU_TAG]="KSU_REF"
	[APPLY_KSU_PATCH]="_LEGACY_APPLY_KSU_PATCH"
	[ENABLE_KERNELSU]="_LEGACY_ENABLE_KERNELSU"
)

# ----------------------------------------------------------------- parsing ---

# Clean a raw RHS value: trim whitespace, handle outer quotes & inline comments.
_cfg_clean_value() {
	local raw=$1
	# Trim leading whitespace
	raw=${raw#"${raw%%[![:space:]]*}"}

	local first=${raw:0:1}
	if [ "$first" = '"' ] || [ "$first" = "'" ]; then
		local rest=${raw:1}
		if [[ "$rest" == *"$first"* ]]; then
			# Extract up to the matching quote; trailing text after it may be an inline comment.
			local quoted=${rest%%"$first"*}
			local after=${rest#*"$first"}
			after=${after#"${after%%[![:space:]]*}"}
			if [ -z "$after" ] || [[ "$after" == \#* ]]; then
				printf '%s' "$quoted"
				return 0
			fi
		fi
	fi

	# Unquoted value: strip inline comment preceded by whitespace (` # ...`),
	# preserving `#` inside URLs or values without preceding whitespace.
	raw=$(printf '%s' "$raw" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]+$//')
	printf '%s' "$raw"
}

declare -A FILE_CFG=()
declare -A FILE_HAS=()

load_config_file() {
	local file=$1
	FILE_CFG=()
	FILE_HAS=()
	[ -f "$file" ] || return 0

	local line key val
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%$'\r'}
		# Skip blank lines and full-line comments.
		[[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
		if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_-]*)[[:space:]]*[=:](.*)$ ]]; then
			key=${BASH_REMATCH[1]}
			val=$(_cfg_clean_value "${BASH_REMATCH[2]}")
			# First non-comment line wins, matching historical cfg_read semantics.
			if [ -z "${FILE_HAS[$key]+set}" ]; then
				FILE_HAS[$key]=1
				FILE_CFG[$key]=$val
			fi
		fi
	done <"$file"
}

# cfg_read FILE KEY -- helper to read a single key directly from FILE.
cfg_read() {
	local file=$1 key=$2
	[ -f "$file" ] || return 0
	load_config_file "$file"
	if [ -n "${FILE_HAS[$key]+set}" ]; then
		printf '%s' "${FILE_CFG[$key]}"
	fi
}

resolve() {
	load_config_file "$CONFIG_FILE"

	local key val in_var in_val
	for key in "${!DEFAULTS[@]}"; do
		val=${DEFAULTS[$key]}

		if [ -n "${FILE_HAS[$key]+set}" ]; then
			val=${FILE_CFG[$key]}
		fi

		# Workflow inputs win over the file, but only when actually provided.
		# The sentinel "config" means "leave the config file's value alone".
		in_var="IN_${key}"
		in_val=${!in_var:-}
		if [ -n "$in_val" ] && [ "$in_val" != "config" ]; then
			val=$in_val
		fi

		CFG[$key]=$val
	done

	# Fold legacy keys in only where the modern key was not already set.
	local legacy modern lv
	for legacy in "${!ALIASES[@]}"; do
		modern=${ALIASES[$legacy]}
		[ -n "${FILE_HAS[$legacy]+set}" ] || continue
		lv=${FILE_CFG[$legacy]}
		case "$modern" in
			_LEGACY_*) CFG[$modern]=$lv ;;
			*)
				# Only honour the legacy spelling when the modern one is absent
				# from the file and no workflow input overrode it.
				in_var="IN_${modern}"
				in_val=${!in_var:-}
				if [ -z "${FILE_HAS[$modern]+set}" ] && { [ -z "$in_val" ] || [ "$in_val" = "config" ]; }; then
					CFG[$modern]=$lv
					debug "legacy key ${legacy} -> ${modern}=${lv}"
				fi
				;;
		esac
	done
}

# --------------------------------------------- legacy compatibility bridge ---

# Old config.env used ENABLE_KERNELSU=true plus KERNELSU_TAG to mean
# "install tiann/KernelSU". Translate that into the new variant selector so
# existing forks keep building without editing anything.
apply_legacy_bridge() {
	local legacy_enable=${CFG[_LEGACY_ENABLE_KERNELSU]:-}
	local legacy_patch=${CFG[_LEGACY_APPLY_KSU_PATCH]:-}

	if [ "${CFG[KSU_VARIANT]}" = "none" ] && is_true "$legacy_enable"; then
		CFG[KSU_VARIANT]="kernelsu"
		warn "config.env uses the legacy ENABLE_KERNELSU flag; treating it as KSU_VARIANT=kernelsu."
		warn "Set KSU_VARIANT explicitly to pick a fork (kernelsu-next, sukisu-nova, resukisu, ...)."
	fi

	if [ "${CFG[KSU_VARIANT]}" = "sukisu-ultra" ]; then
		CFG[KSU_VARIANT]="sukisu-nova"
		warn "KSU_VARIANT=sukisu-ultra was renamed to sukisu-nova (SukiSU-Nova/SukiSU-Nova); using sukisu-nova."
	fi

	# APPLY_KSU_PATCH used to mean "run the bundled sed script to add manual
	# hooks". That is now the 'manual' hook mode.
	if is_true "$legacy_patch" && [ "${CFG[KSU_HOOK_MODE]}" = "auto" ]; then
		CFG[KSU_HOOK_MODE]="manual"
		warn "config.env uses the legacy APPLY_KSU_PATCH flag; treating it as KSU_HOOK_MODE=manual."
	fi

	# DISABLE_LTO=true maps to LTO_MODE=none unless LTO_MODE was set explicitly.
	if is_true "${CFG[DISABLE_LTO]}" && [ "${CFG[LTO_MODE]}" = "default" ]; then
		CFG[LTO_MODE]="none"
	fi

	unset 'CFG[_LEGACY_ENABLE_KERNELSU]' 'CFG[_LEGACY_APPLY_KSU_PATCH]'
}

# -------------------------------------------------------------- validation ---

validate() {
	local errors=0
	_err() { warn "config: $*"; errors=$((errors + 1)); }

	[ -n "${CFG[KERNEL_SOURCE]}" ]        || _err "KERNEL_SOURCE is required"
	[ -n "${CFG[KERNEL_SOURCE_BRANCH]}" ] || _err "KERNEL_SOURCE_BRANCH is required"
	[ -n "${CFG[KERNEL_CONFIG]}" ]        || _err "KERNEL_CONFIG is required"
	[ -n "${CFG[KERNEL_IMAGE_NAME]}" ]    || _err "KERNEL_IMAGE_NAME is required"

	case "${CFG[ARCH]}" in
		arm64 | arm | x86_64 | riscv) ;;
		*) _err "ARCH must be one of arm64/arm/x86_64/riscv (got '${CFG[ARCH]}')" ;;
	esac

	case "${CFG[KSU_VARIANT]}" in
		none | kernelsu | kernelsu-next | sukisu-nova | sukisu-ultra | resukisu | rsuntk | custom) ;;
		backslashxx)
			_err "KSU_VARIANT=backslashxx was removed because upstream backslashxx/KernelSU was deleted; use rsuntk, resukisu, kernelsu-next, or custom with KSU_CUSTOM_REPO" ;;
		*) _err "unknown KSU_VARIANT '${CFG[KSU_VARIANT]}'" ;;
	esac

	if [ "${CFG[KSU_VARIANT]}" = "custom" ] && [ -z "${CFG[KSU_CUSTOM_REPO]}" ]; then
		_err "KSU_VARIANT=custom requires KSU_CUSTOM_REPO"
	fi

	case "${CFG[KSU_HOOK_MODE]}" in
		auto | kprobes | manual | tracepoint | syscall | none) ;;
		*) _err "unknown KSU_HOOK_MODE '${CFG[KSU_HOOK_MODE]}'" ;;
	esac

	if { [ -n "${CFG[KSU_EXPECTED_SIZE]}" ] && [ -z "${CFG[KSU_EXPECTED_HASH]}" ]; } || \
	   { [ -z "${CFG[KSU_EXPECTED_SIZE]}" ] && [ -n "${CFG[KSU_EXPECTED_HASH]}" ]; }; then
		_err "KSU_EXPECTED_SIZE and KSU_EXPECTED_HASH must both be set when customizing the manager signature"
	fi

	if [ "${CFG[KSU_VARIANT]}" = "none" ]; then
		is_true "${CFG[ENABLE_SUSFS]}" &&
			_err "ENABLE_SUSFS requires a KSU_VARIANT other than 'none'"
		is_true "${CFG[ENABLE_KPM]}" &&
			_err "ENABLE_KPM requires KSU_VARIANT=sukisu-nova"
		is_true "${CFG[ENABLE_HIDE_STUFF]}" &&
			_err "ENABLE_HIDE_STUFF requires a KSU_VARIANT other than 'none'"
	fi

	# KPM is a SukiSU-Nova feature and its patch_linux tool is 64-bit only.
	if is_true "${CFG[ENABLE_KPM]}"; then
		[ "${CFG[KSU_VARIANT]}" = "sukisu-nova" ] || [ "${CFG[KSU_VARIANT]}" = "sukisu-ultra" ] ||
			_err "ENABLE_KPM is only supported with KSU_VARIANT=sukisu-nova (got '${CFG[KSU_VARIANT]}')"
		[ "${CFG[ARCH]}" = "arm64" ] ||
			_err "ENABLE_KPM requires ARCH=arm64"
	fi

	case "${CFG[LTO_MODE]}" in
		default | thin | full | none) ;;
		*) _err "LTO_MODE must be one of default/thin/full/none (got '${CFG[LTO_MODE]}')" ;;
	esac

	case "${CFG[AK3_MODE]}" in
		auto | gki | legacy) ;;
		*) _err "AK3_MODE must be one of auto/gki/legacy (got '${CFG[AK3_MODE]}')" ;;
	esac

	case "${CFG[BOOT_IMG_BACKEND]}" in
		auto | mkbootimg | magiskboot) ;;
		*) _err "BOOT_IMG_BACKEND must be one of auto/mkbootimg/magiskboot (got '${CFG[BOOT_IMG_BACKEND]}')" ;;
	esac

	case "${CFG[ENABLE_NOTIFICATIONS]}" in
		auto | true | false) ;;
		*) _err "ENABLE_NOTIFICATIONS must be one of auto/true/false (got '${CFG[ENABLE_NOTIFICATIONS]}')" ;;
	esac

	if is_true "${CFG[BUILD_BOOT_IMG]}" && [ -z "${CFG[SOURCE_BOOT_IMAGE]}" ]; then
		_err "BUILD_BOOT_IMG=true requires SOURCE_BOOT_IMAGE"
	fi

	if is_true "${CFG[USE_CUSTOM_CLANG]}" && [ -z "${CFG[CUSTOM_CLANG_SOURCE]}" ]; then
		_err "USE_CUSTOM_CLANG=true requires CUSTOM_CLANG_SOURCE"
	fi

	if is_true "${CFG[USE_CUSTOM_GCC_64]}" && [ -z "${CFG[CUSTOM_GCC_64_SOURCE]}" ]; then
		_err "USE_CUSTOM_GCC_64=true requires CUSTOM_GCC_64_SOURCE"
	fi

	if is_true "${CFG[USE_CUSTOM_GCC_32]}" && [ -z "${CFG[CUSTOM_GCC_32_SOURCE]}" ]; then
		_err "USE_CUSTOM_GCC_32=true requires CUSTOM_GCC_32_SOURCE"
	fi

	if is_true "${CFG[USE_GCC_COMPILER]}"; then
		is_true "${CFG[USE_LLVM]}" &&
			_err "USE_GCC_COMPILER=true cannot be combined with USE_LLVM=true"
		if ! is_true "${CFG[ENABLE_GCC_ARM64]}" && ! is_true "${CFG[USE_CUSTOM_GCC_64]}"; then
			_err "USE_GCC_COMPILER=true requires ENABLE_GCC_ARM64=true or USE_CUSTOM_GCC_64=true"
		fi
	fi

	if is_true "${CFG[USE_CUSTOM_ANYKERNEL3]}" && [ -z "${CFG[CUSTOM_ANYKERNEL3_SOURCE]}" ]; then
		_err "USE_CUSTOM_ANYKERNEL3=true requires CUSTOM_ANYKERNEL3_SOURCE"
	fi

	[ "$errors" -eq 0 ] || die "${errors} configuration error(s); fix ${CONFIG_FILE} or the workflow inputs"
}

# ------------------------------------------------------------------- main ---

main() {
	declare -Ag CFG=()
	resolve
	apply_legacy_bridge
	validate

	# Derive the device label from the defconfig name, as before.
	local device
	device=$(printf '%s' "${CFG[KERNEL_CONFIG]}" | sed 's!.*/!!; s/_defconfig$//; s/_user$//; s/-perf$//')
	[ -n "${CFG[KERNEL_NAME]}" ] && device=${CFG[KERNEL_NAME]}
	CFG[DEVICE]=$device

	summary "### Build configuration"
	summary ""
	summary "| Item | Value |"
	summary "| --- | --- |"

	group "Resolved configuration"
	local key
	for key in $(printf '%s\n' "${!CFG[@]}" | sort); do
		printf '  %-32s = %s\n' "$key" "${CFG[$key]}"
		export_env "$key" "${CFG[$key]}"
	done
	endgroup

	export_env BUILD_TIME "$(TZ=${BUILD_TZ:-Asia/Shanghai} date '+%Y%m%d%H%M')"

	ok "configuration resolved (device: ${device})"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	main
fi
