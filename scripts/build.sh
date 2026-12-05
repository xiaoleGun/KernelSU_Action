#!/usr/bin/env bash
# Prepare the defconfig, verify effective Kconfig, and compile the kernel.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/kernelsu.sh
. "$(dirname "${BASH_SOURCE[0]}")/kernelsu.sh"
# shellcheck source=scripts/patches.sh
. "$(dirname "${BASH_SOURCE[0]}")/patches.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
OUT="${KERNEL_DIR}/out"

DEFCONFIG_PATH="${KERNEL_DIR}/arch/${ARCH}/configs/${KERNEL_CONFIG:-}"

# ------------------------------------------------------------- defconfig ---

prepare_defconfig() {
	group "Preparing defconfig"
	: "${KERNEL_CONFIG:?KERNEL_CONFIG must be set}"
	[ -f "$DEFCONFIG_PATH" ] \
		|| die "defconfig not found: arch/${ARCH}/configs/${KERNEL_CONFIG}
       Available: $(find "${KERNEL_DIR}/arch/${ARCH}/configs/" -maxdepth 2 -type f -exec basename {} \; 2>/dev/null | head -20 | tr '\n' ' ')"

	cp "$DEFCONFIG_PATH" "${WORKSPACE}/defconfig.orig"

	local kver
	kver=$(kernel_version "$KERNEL_DIR" || echo "0.0")

	if [ "${KSU_VARIANT:-none}" != "none" ]; then
		kconf_enable "$DEFCONFIG_PATH" CONFIG_KSU
		ksu_hook_configs "${KSU_VARIANT}" "${KSU_HOOK_MODE:-auto}" "$DEFCONFIG_PATH" "$kver"

		if is_true "${ENABLE_SUSFS:-false}"; then
			susfs_defconfig "$DEFCONFIG_PATH"
		fi

		if is_true "${ENABLE_KPM:-false}"; then
			# patch_linux resolves symbols at runtime, so kallsyms must be complete.
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_KPM=y CONFIG_KALLSYMS=y CONFIG_KALLSYMS_ALL=y
		fi
	fi

	if is_true "${ENABLE_BBG:-false}"; then
		bbg_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_LXC:-false}"; then
		lxc_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_DOCKER:-false}"; then
		docker_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_BBR:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_TCP_CONG_ADVANCED=y CONFIG_TCP_CONG_BBR=y CONFIG_DEFAULT_BBR=y
	fi

	if is_true "${ENABLE_ZRAM_OPTIMIZE:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_ZRAM=y CONFIG_ZSMALLOC=y CONFIG_CRYPTO_LZ4=y CONFIG_ZRAM_DEF_COMP_LZ4=y
	fi

	# Overlayfs backs KernelSU's module mounts and container storage drivers.
	if is_true "${ADD_OVERLAYFS_CONFIG:-false}"; then
		kconf_enable "$DEFCONFIG_PATH" CONFIG_OVERLAY_FS
	fi

	# Kept as a standalone switch for kernels that need kprobes for their own
	# reasons, independent of the hook mode.
	if is_true "${ADD_KPROBES_CONFIG:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_MODULES=y CONFIG_KPROBES=y CONFIG_HAVE_KPROBES=y CONFIG_KPROBE_EVENTS=y
	fi

	local lto=${LTO_MODE:-default}
	if is_true "${DISABLE_LTO:-false}" && [ "$lto" = "default" ]; then
		lto="none"
	fi
	case "$lto" in
		none)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO=n CONFIG_LTO_CLANG=n CONFIG_LTO_CLANG_FULL=n \
				CONFIG_LTO_CLANG_THIN=n CONFIG_THINLTO=n CONFIG_LTO_NONE=y ;;
		thin)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO_NONE=n CONFIG_LTO_CLANG_FULL=n \
				CONFIG_LTO=y CONFIG_LTO_CLANG=y CONFIG_LTO_CLANG_THIN=y CONFIG_THINLTO=y ;;
		full)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO_NONE=n CONFIG_LTO_CLANG_THIN=n CONFIG_THINLTO=n \
				CONFIG_LTO=y CONFIG_LTO_CLANG=y CONFIG_LTO_CLANG_FULL=y ;;
		default) ;;
	esac

	if is_true "${DISABLE_CC_WERROR:-false}"; then
		kconf_disable "$DEFCONFIG_PATH" CONFIG_CC_WERROR
	fi

	# Free-form extras: one CONFIG_x=y per line, or space separated.
	if [ -n "${EXTRA_DEFCONFIG:-}" ]; then
		local kv
		# shellcheck disable=SC2086
		for kv in $(printf '%s' "$EXTRA_DEFCONFIG" | tr '\n' ' '); do
			[ -n "$kv" ] || continue
			case "$kv" in
				*=*) kconf_set "$DEFCONFIG_PATH" "${kv%%=*}" "${kv#*=}" ;;
				*)   warn "ignoring malformed EXTRA_DEFCONFIG entry '${kv}' (want CONFIG_X=y)" ;;
			esac
		done
	fi

	# A stable LOCALVERSION keeps artifact names predictable. Without this the
	# tree appends "-dirty" or "-g<sha>" as soon as any patch touches a file.
	if [ -n "${KERNEL_NAME:-}" ]; then
		kconf_set "$DEFCONFIG_PATH" CONFIG_LOCALVERSION "\"-${KERNEL_NAME}\""
		kconf_disable "$DEFCONFIG_PATH" CONFIG_LOCALVERSION_AUTO
		if [ -f "${KERNEL_DIR}/scripts/setlocalversion" ]; then
			sed_i 's/-dirty//g' "${KERNEL_DIR}/scripts/setlocalversion"
		fi
	fi

	mkdir -p "${WORKSPACE}/diagnostics"
	diff -u "${WORKSPACE}/defconfig.orig" "$DEFCONFIG_PATH" >"${WORKSPACE}/diagnostics/defconfig.diff" || true
	info "defconfig changes:"
	sed -n '4,$p' "${WORKSPACE}/diagnostics/defconfig.diff" | sed 's/^/    /' || true
	endgroup
}

# ------------------------------------------------------- effective .config ---

# Verify that critical Kconfig symbols actually survived `make <defconfig>`
# rather than being silently dropped by unmet dependencies.
verify_effective_config() {
	local dotconfig=$1
	[ -f "$dotconfig" ] || die "effective .config not found at ${dotconfig}"

	mkdir -p "${WORKSPACE}/diagnostics"
	cp "$dotconfig" "${WORKSPACE}/diagnostics/effective.config"

	local failures=0
	_req() {
		local sym=$1 reason=$2
		if ! kconf_is_enabled "$dotconfig" "$sym"; then
			warn "effective .config missing ${sym}=y (${reason})"
			failures=$((failures + 1))
		fi
	}

	if [ "${KSU_VARIANT:-none}" != "none" ]; then
		_req CONFIG_KSU "KSU_VARIANT=${KSU_VARIANT}"
	fi
	if is_true "${ENABLE_SUSFS:-false}"; then
		_req CONFIG_KSU_SUSFS "ENABLE_SUSFS=true"
	fi
	if is_true "${ENABLE_KPM:-false}"; then
		_req CONFIG_KPM "ENABLE_KPM=true"
		_req CONFIG_KALLSYMS_ALL "ENABLE_KPM=true"
	fi
	if is_true "${ENABLE_BBG:-false}"; then
		_req CONFIG_BBG "ENABLE_BBG=true"
	fi
	if is_true "${ADD_OVERLAYFS_CONFIG:-false}"; then
		_req CONFIG_OVERLAY_FS "ADD_OVERLAYFS_CONFIG=true"
	fi

	local need_lxc=false need_docker=false
	is_true "${ENABLE_LXC:-false}" && need_lxc=true
	is_true "${ENABLE_DOCKER:-false}" && need_docker=true

	if $need_lxc || $need_docker; then
		local sym
		local -a req_common=(
			CONFIG_NAMESPACES CONFIG_NET_NS CONFIG_PID_NS CONFIG_IPC_NS CONFIG_UTS_NS
			CONFIG_CGROUPS CONFIG_CGROUP_DEVICE CONFIG_CGROUP_FREEZER CONFIG_MEMCG
			CONFIG_BRIDGE CONFIG_VETH CONFIG_POSIX_MQUEUE CONFIG_SYSVIPC
		)
		for sym in "${req_common[@]}"; do
			_req "$sym" "container support (LXC/Docker)"
		done

		if kconf_is_enabled "$dotconfig" CONFIG_ANDROID_PARANOID_NETWORK; then
			warn "effective .config still has CONFIG_ANDROID_PARANOID_NETWORK=y (breaks container networking)"
			failures=$((failures + 1))
		fi

		if $need_lxc; then
			local -a req_lxc=(CONFIG_UNIX98_PTYS CONFIG_BLK_DEV_LOOP)
			for sym in "${req_lxc[@]}"; do
				_req "$sym" "ENABLE_LXC=true"
			done
			local opt_lxc=0
			for sym in CONFIG_USER_NS CONFIG_CHECKPOINT_RESTORE; do
				if kconf_is_enabled "$dotconfig" "$sym"; then
					opt_lxc=$((opt_lxc + 1))
				else
					warn "LXC optional symbol not enabled in .config: ${sym}"
				fi
			done
			ok "LXC config verified (${#req_common[@]}+${#req_lxc[@]} mandatory, ${opt_lxc}/2 optional)"
		fi

		if $need_docker; then
			local -a req_docker=(
				CONFIG_OVERLAY_FS CONFIG_BRIDGE_NETFILTER
				CONFIG_NETFILTER_XT_MATCH_ADDRTYPE CONFIG_NETFILTER_XT_MATCH_CONNTRACK
			)
			for sym in "${req_docker[@]}"; do
				_req "$sym" "ENABLE_DOCKER=true"
			done
			local opt_docker=0
			for sym in CONFIG_USER_NS CONFIG_IP_NF_NAT CONFIG_IP_NF_TARGET_MASQUERADE CONFIG_IP_VS CONFIG_NF_TABLES CONFIG_BLK_DEV_DM; do
				if kconf_is_enabled "$dotconfig" "$sym"; then
					opt_docker=$((opt_docker + 1))
				else
					warn "Docker optional symbol not enabled in .config: ${sym}"
				fi
			done
			ok "Docker config verified (${#req_common[@]}+${#req_docker[@]} mandatory, ${opt_docker}/6 optional)"
		fi
	fi

	[ "$failures" -eq 0 ] || die "${failures} required Kconfig symbol(s) were dropped during defconfig expansion; check dependencies or see diagnostics/effective.config"
	ok "effective .config verified"
}

# ----------------------------------------------------------------- build ---

declare -a MAKE_ARGS=()

build_make_args() {
	MAKE_ARGS=("O=out" "ARCH=${ARCH}")
	local cmd_str token
	for cmd_str in "${CUSTOM_CMDS:-}" "${EXTRA_CMDS:-}"; do
		[ -n "$cmd_str" ] || continue
		while IFS= read -r -d '' token; do
			[ -n "$token" ] && MAKE_ARGS+=("$token")
		done < <(python3 -c '
import shlex, sys
for tok in shlex.split(sys.argv[1]):
    sys.stdout.buffer.write(tok.encode("utf-8") + b"\0")
' "$cmd_str")
	done

	[ -n "${GCC_64:-}" ] && MAKE_ARGS+=("$GCC_64")
	[ -n "${GCC_32:-}" ] && MAKE_ARGS+=("$GCC_32")

	if is_true "${USE_LLVM:-false}"; then
		MAKE_ARGS+=("LLVM=1" "LLVM_IAS=1")
		if [ -z "${GCC_64:-}" ]; then
			case "$ARCH" in
				arm64) MAKE_ARGS+=("CROSS_COMPILE=aarch64-linux-gnu-") ;;
				arm)   MAKE_ARGS+=("CROSS_COMPILE=arm-linux-gnueabi-") ;;
				riscv) MAKE_ARGS+=("CROSS_COMPILE=riscv64-linux-gnu-") ;;
				x86_64) ;;
			esac
		fi
	fi
}

build_kernel() {
	group "Building kernel"
	[ -n "${CLANG_PATH:-}" ] && export PATH="${CLANG_PATH}:${PATH}"
	export KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-Github-Action}
	export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-kernelsu-action}

	# DISABLE_LTO is this action's boolean configuration switch, but several
	# Android kernel trees use the same Make variable for compiler flags (for
	# example, "-fno-lto"). Leaving our value in the environment makes a
	# non-LTO build invoke `clang ... false ...`. prepare_defconfig() has
	# already consumed it, so let Kbuild own the name from this point on.
	unset DISABLE_LTO

	# Custom manager signature, when the user builds their own manager APK.
	if [ -n "${KSU_EXPECTED_SIZE:-}" ] && [ -n "${KSU_EXPECTED_HASH:-}" ]; then
		export KSU_EXPECTED_SIZE KSU_EXPECTED_HASH
		info "using custom manager signature (size=${KSU_EXPECTED_SIZE})"
	fi

	build_make_args

	local base_cc="clang"
	if is_true "${USE_GCC_COMPILER:-false}"; then
		base_cc="${GCC_64_PREFIX:-}gcc"
	fi
	local cc="$base_cc"
	local ccache_active=false
	if ! is_true "${DRY_RUN:-false}" && is_true "${ENABLE_CCACHE:-true}" && command -v ccache >/dev/null 2>&1; then
		cc="ccache ${base_cc}"
		ccache_active=true
		export CCACHE_DIR="${CCACHE_DIR:-${WORKSPACE}/.ccache}"
		mkdir -p "$CCACHE_DIR"
		ccache -M "${CCACHE_MAXSIZE:-2G}" >/dev/null 2>&1 || true
		ccache -z >/dev/null 2>&1 || true
		info "ccache enabled (dir: ${CCACHE_DIR})"
	fi

	local jobs
	: "${KERNEL_CONFIG:?KERNEL_CONFIG must be set}"
	jobs=$(cpu_count)
	cd "$KERNEL_DIR"
	info "make -j${jobs} CC=${base_cc} ${MAKE_ARGS[*]} ${KERNEL_CONFIG}"
	make -j"$jobs" CC="$base_cc" "${MAKE_ARGS[@]}" "${KERNEL_CONFIG}" \
		|| die "defconfig generation failed"

	verify_effective_config "${OUT}/.config"

	if is_true "${DRY_RUN:-false}"; then
		ok "dry-run complete: patches and effective .config verified; skipping compilation"
		summary "| Mode | dry-run (patches & \`.config\` verified) |"
		endgroup
		return 0
	fi

	info "make -j${jobs} CC=${cc} ${MAKE_ARGS[*]}"
	make -j"$jobs" CC="$cc" "${MAKE_ARGS[@]}" \
		|| die "kernel build failed"

	if $ccache_active; then
		info "ccache statistics:"
		ccache -s || true
	fi

	endgroup
}

# --------------------------------------------------------------- verify ---

check_output() {
	if is_true "${DRY_RUN:-false}"; then
		info "dry-run mode active; skipping build output verification"
		return 0
	fi

	group "Checking build output"
	local boot="${OUT}/arch/${ARCH}/boot"
	local image="${boot}/${KERNEL_IMAGE_NAME}"

	[ -f "$image" ] || die "expected kernel image not found: ${image}
       Built files: $(find "$boot" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | tr '\n' ' ')
       Check that KERNEL_IMAGE_NAME matches what your kernel produces."

	ok "kernel image: ${KERNEL_IMAGE_NAME} ($(du -h "$image" | cut -f1))"
	export_env CHECK_FILE_IS_OK true

	if is_true "${NEED_DTBO:-false}"; then
		[ -f "${boot}/dtbo.img" ] || die "NEED_DTBO=true but ${boot}/dtbo.img was not produced"
		export_env CHECK_DTBO_IS_OK true
		ok "dtbo.img present"
	fi

	# KPM rewrites the image in place, so it has to happen after the build and
	# before packaging.
	if is_true "${ENABLE_KPM:-false}"; then
		kpm_patch_image "$image"
	fi

	# Record the version string the kernel actually reports.
	if [ -f "${OUT}/include/generated/utsrelease.h" ]; then
		local rel
		rel=$(sed -nE 's/.*UTS_RELEASE[[:space:]]+"([^"]+)".*/\1/p' "${OUT}/include/generated/utsrelease.h")
		export_env KERNEL_RELEASE "$rel"
		ok "kernel release: ${rel}"
		summary "| Kernel release | \`${rel}\` |"
	fi
	endgroup
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		defconfig) prepare_defconfig ;;
		compile)   build_kernel ;;
		check)     check_output ;;
		all)       prepare_defconfig; build_kernel; check_output ;;
		*) die "unknown build step '$1'" ;;
	esac
fi
