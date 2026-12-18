#!/usr/bin/env bash
# Self-contained unit test suite for KernelSU Action scripts.
# Run with bash 4+ (on macOS: /opt/homebrew/bin/bash tests/run_tests.sh).

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
. "${REPO_ROOT}/scripts/lib.sh"

# Ensure runner-provided GITHUB_ENV / GITHUB_STEP_SUMMARY do not hijack LOCAL_ENV_FILE
# or get polluted during unit tests.
unset GITHUB_ENV GITHUB_STEP_SUMMARY

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0

assert_eq() {
	local actual=$1 expected=$2 label=$3
	if [ "$actual" = "$expected" ]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		warn "FAIL [${label}]: expected '${expected}', got '${actual}'"
	fi
}

assert_ok() {
	local label=$1; shift
	if "$@"; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		warn "FAIL [${label}]: expected zero exit code from: $*"
	fi
}

assert_fail() {
	local label=$1; shift
	if ( "$@" ) >/dev/null 2>&1; then
		FAIL=$((FAIL + 1))
		warn "FAIL [${label}]: expected non-zero exit code from: $*"
	else
		PASS=$((PASS + 1))
	fi
}

assert_contains() {
	local file=$1 pattern=$2 label=$3
	if grep -qE "$pattern" "$file" 2>/dev/null; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		warn "FAIL [${label}]: '${file}' does not match /${pattern}/"
	fi
}

assert_not_contains() {
	local file=$1 pattern=$2 label=$3
	if grep -qE "$pattern" "$file" 2>/dev/null; then
		FAIL=$((FAIL + 1))
		warn "FAIL [${label}]: '${file}' unexpectedly matches /${pattern}/"
	else
		PASS=$((PASS + 1))
	fi
}

# ================================================================ lib.sh ===
test_lib() {
	info "Testing scripts/lib.sh"

	assert_ok "ver_ge equal" ver_ge "5.10" "5.10"
	assert_ok "ver_ge greater" ver_ge "6.6" "5.9"
	assert_fail "ver_ge lesser" ver_ge "4.19" "5.9"

	assert_ok "is_true true" is_true "true"
	assert_ok "is_true YES" is_true "YES"
	assert_ok "is_true 1" is_true "1"
	assert_fail "is_true false" is_true "false"
	assert_fail "is_true empty" is_true ""

	assert_ok "is_commit_sha 40hex" is_commit_sha "0123456789abcdef0123456789abcdef01234567"
	assert_ok "is_commit_sha 7hex" is_commit_sha "bc7cd1c"
	assert_fail "is_commit_sha branch" is_commit_sha "main-kernel"

	local kc="${TMP_ROOT}/defconfig"
	printf 'CONFIG_FOO=y\n# CONFIG_BAR is not set\n' >"$kc"
	kconf_set "$kc" CONFIG_FOO n
	kconf_set "$kc" BAR y
	assert_eq "$(kconf_value "$kc" CONFIG_FOO)" "n" "kconf disable"
	assert_eq "$(kconf_get "$kc" CONFIG_BAR)" "y" "kconf enable"
	assert_ok "kconf_is_enabled BAR" kconf_is_enabled "$kc" CONFIG_BAR
	assert_fail "kconf_is_enabled FOO" kconf_is_enabled "$kc" CONFIG_FOO

	local kdir="${TMP_ROOT}/kver"
	mkdir -p "$kdir"
	printf 'VERSION = 6\nPATCHLEVEL = 6\n' >"${kdir}/Makefile"
	assert_eq "$(kernel_version "$kdir")" "6.6" "kernel_version"

	# apply_patch clean, idempotent, and reject-without-partial-apply
	local pdir="${TMP_ROOT}/patch_work"
	mkdir -p "$pdir"
	printf 'line1\nline2\nline3\n' >"${pdir}/hello.txt"
	cat >"${pdir}/good.patch" <<'EOF'
--- a/hello.txt
+++ b/hello.txt
@@ -1,3 +1,3 @@
 line1
-line2
+line2_patched
 line3
EOF
	assert_ok "apply_patch clean" bash -c "cd '$pdir' && . '${REPO_ROOT}/scripts/lib.sh' && apply_patch '${pdir}/good.patch' 1 >/dev/null 2>&1"
	assert_contains "${pdir}/hello.txt" "line2_patched" "apply_patch content"
	assert_ok "apply_patch idempotent" bash -c "cd '$pdir' && . '${REPO_ROOT}/scripts/lib.sh' && apply_patch '${pdir}/good.patch' 1 >/dev/null 2>&1"

	printf 'alpha\nbeta\ngamma\n' >"${pdir}/bad.txt"
	cat >"${pdir}/bad.patch" <<'EOF'
--- a/bad.txt
+++ b/bad.txt
@@ -1,3 +1,3 @@
 alpha
-beta
+beta_changed
 gamma
@@ -10,3 +10,3 @@
 missing1
-missing2
+missing3
 missing4
EOF
	local rc=0 mode
	( cd "$pdir" && apply_patch bad.patch ) >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" 1 "apply_patch partial reject"
	assert_not_contains "${pdir}/bad.txt" "beta_changed" "apply_patch no half-apply"

	# Only fuzz=3 can ignore the mismatched context next to the changed line.
	printf 'alpha\nbeta\ngamma\nold\ndelta\nepsilon\nzeta\n' >"${pdir}/fuzzy.txt"
	cat >"${pdir}/fuzzy.patch" <<'EOF'
--- a/fuzzy.txt
+++ b/fuzzy.txt
@@ -1,7 +1,7 @@
 alpha
 beta
 drifted
-old
+new
 delta
 epsilon
 zeta
EOF
	for mode in first repeat; do
		rc=0
		( cd "$pdir" && apply_patch fuzzy.patch ) >/dev/null 2>&1 || rc=$?
		assert_eq "$rc" 0 "apply_patch fuzz=3 $mode"
	done
	assert_contains "${pdir}/fuzzy.txt" '^new$' "apply_patch fuzz=3 content"

	rc=0
	( patch() { return 2; }; apply_patch "${pdir}/good.patch" ) >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" 2 "apply_patch dry-run error"

	# A real write can fail after a successful dry run. The caller's ||
	# disables errexit, so apply_patch must propagate the error explicitly.
	for mode in normal fuzzy; do
		rc=0
		(
			patch() {
				[[ " $* " == *" --dry-run "* ]] || return 1
				[[ " $* " != *" -R "* ]] || return 1
				[[ "$mode" == normal || " $* " == *" --fuzz=3 "* ]]
			}
			apply_patch "${pdir}/good.patch"
		) >/dev/null 2>&1 || rc=$?
		assert_eq "$rc" 2 "apply_patch $mode write failure"
	done

	# export_env with LOCAL_ENV_FILE
	local lenv="${TMP_ROOT}/local.env"
	(
		unset GITHUB_ENV
		export LOCAL_ENV_FILE="$lenv"
		export_env TEST_K "hello world=1"
	)
	assert_contains "$lenv" "export TEST_K=" "export_env local file"
}

# ============================================================== config.sh ===
test_config() {
	info "Testing scripts/config.sh"
	local cfg_file="${TMP_ROOT}/test.env"
	cat >"$cfg_file" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel#frag
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=vendor/test_defconfig
KERNEL_IMAGE_NAME=Image
KERNEL_NAME="my-dev" # inline comment
EXTRA_CMDS:LD=ld.lld KCFLAGS="-Wno-error=strict-prototypes -O2"
CUSTOM_GCC_64_BIN=
ENABLE_KERNELSU=true
KERNELSU_TAG=v0.9.5
APPLY_KSU_PATCH=true
DISABLE-LTO=true
EOF

	local out_env="${TMP_ROOT}/cfg.out"
	(
		export CONFIG_ENV="$cfg_file"
		export LOCAL_ENV_FILE="$out_env"
		export IN_KSU_VARIANT="config"
		export IN_KSU_REF="config"
		unset GITHUB_ENV GITHUB_STEP_SUMMARY
		bash "${REPO_ROOT}/scripts/config.sh" >/dev/null
	)
	assert_contains "$out_env" 'export DEVICE=my-dev$' "config quoted + inline comment"
	assert_contains "$out_env" 'export CUSTOM_GCC_64_BIN=' "config explicit empty override"
	assert_contains "$out_env" 'export KSU_VARIANT=kernelsu$' "config legacy ENABLE_KERNELSU"
	assert_contains "$out_env" 'export KSU_REF=v0\.9\.5$' "config legacy KERNELSU_TAG + sentinel"
	assert_contains "$out_env" 'export KSU_HOOK_MODE=manual$' "config legacy APPLY_KSU_PATCH"
	assert_contains "$out_env" 'export LTO_MODE=none$' "config DISABLE-LTO -> LTO_MODE=none"
	assert_contains "$out_env" 'https://github.com/example/kernel#frag' "config URL with # preserved"

	# Plain kernel + LXC only, and Docker only, must both be allowed independently
	local plain_lxc="${TMP_ROOT}/plain_lxc.env"
	cat >"$plain_lxc" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=none
ENABLE_LXC=true
EOF
	assert_ok "none + ENABLE_LXC allowed" env CONFIG_ENV="$plain_lxc" bash "${REPO_ROOT}/scripts/config.sh" >/dev/null

	local plain_docker="${TMP_ROOT}/plain_docker.env"
	cat >"$plain_docker" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=none
ENABLE_DOCKER=true
EOF
	assert_ok "none + ENABLE_DOCKER allowed" env CONFIG_ENV="$plain_docker" bash "${REPO_ROOT}/scripts/config.sh" >/dev/null

	# Validation failure checks
	local bad_cfg="${TMP_ROOT}/bad.env"
	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=custom
EOF
	assert_fail "custom without repo fails" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=none
ENABLE_HIDE_STUFF=true
EOF
	assert_fail "none + hide_stuff fails" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_EXPECTED_SIZE=123
EOF
	assert_fail "partial signature fails" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
USE_CUSTOM_GCC_64=true
EOF
	assert_fail "custom gcc64 without source fails" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
LTO_MODE=invalid
EOF
	assert_fail "invalid LTO_MODE fails" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	# SukiSU-Nova + legacy sukisu-ultra alias with KPM
	local nova_cfg="${TMP_ROOT}/nova.env"
	local nova_out="${TMP_ROOT}/nova.out"
	cat >"$nova_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=sukisu-ultra
ENABLE_KPM=true
EOF
	assert_ok "sukisu-ultra alias + KPM allowed" env CONFIG_ENV="$nova_cfg" LOCAL_ENV_FILE="$nova_out" bash "${REPO_ROOT}/scripts/config.sh" >/dev/null
	assert_contains "$nova_out" 'export KSU_VARIANT=sukisu-nova$' "sukisu-ultra alias normalizes to sukisu-nova"

	cat >"$nova_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=sukisu-nova
ENABLE_KPM=true
EOF
	assert_ok "sukisu-nova + KPM allowed" env CONFIG_ENV="$nova_cfg" bash "${REPO_ROOT}/scripts/config.sh" >/dev/null

	# GCC-only compiler validation (3.18 / 4.4)
	local gcc_cfg="${TMP_ROOT}/gcc_only.env"
	cat >"$gcc_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image.gz-dtb
USE_GCC_COMPILER=true
ENABLE_GCC_ARM64=true
EOF
	assert_ok "USE_GCC_COMPILER + ENABLE_GCC_ARM64 allowed" env CONFIG_ENV="$gcc_cfg" bash "${REPO_ROOT}/scripts/config.sh" >/dev/null

	cat >"$gcc_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image.gz-dtb
USE_GCC_COMPILER=true
ENABLE_GCC_ARM64=false
EOF
	assert_fail "USE_GCC_COMPILER without GCC fails" env CONFIG_ENV="$gcc_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$gcc_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image.gz-dtb
USE_GCC_COMPILER=true
ENABLE_GCC_ARM64=true
USE_LLVM=true
EOF
	assert_fail "USE_GCC_COMPILER + USE_LLVM fails" env CONFIG_ENV="$gcc_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	cat >"$bad_cfg" <<'EOF'
KERNEL_SOURCE=https://github.com/example/kernel
KERNEL_SOURCE_BRANCH=main
KERNEL_CONFIG=defconfig
KERNEL_IMAGE_NAME=Image
KSU_VARIANT=backslashxx
EOF
	assert_fail "retired backslashxx variant fails cleanly" env CONFIG_ENV="$bad_cfg" bash "${REPO_ROOT}/scripts/config.sh"

	# Ensure no .env file has excessive '====' dividers for mobile readability
	local env_f
	for env_f in "${REPO_ROOT}/config.env" "${REPO_ROOT}/config/"*.env; do
		[ -f "$env_f" ] || continue
		assert_not_contains "$env_f" '====' "$(basename "$env_f") no wide ==== divider"
	done
}

# ============================================================== patches.sh ===
# Exercise susfs_apply against local fixtures without downloading a kernel.
run_susfs_fixture() (
	ref_exists() { return 0; }
	git_clone_ref() { return 0; }
	susfs_apply >"$WORKSPACE/susfs.log" 2>&1
)

test_susfs_patches() {
	local WORKSPACE="$TMP_ROOT/susfs test"
	local REPO_ROOT="$WORKSPACE/action" KERNEL_DIR="$WORKSPACE/kernel"
	local kp="$WORKSPACE/susfs4ksu/kernel_patches"
	local KSU_VARIANT=sukisu-nova KSU_DIR=KernelSU KSU_REF_RESOLVED=builtin
	local KSU_SUSFS_BUNDLED_REFS=builtin SUSFS_BRANCH=auto
	local override="$REPO_ROOT/patches/susfs/50_add_susfs_in_kernel-4.19-sm8250.patch"
	local upstream="$kp/50_add_susfs_in_kernel-4.19.patch"
	mkdir -p "$REPO_ROOT/patches/susfs" "$kp/fs" "$kp/include/linux" \
		"$KERNEL_DIR/fs" "$KERNEL_DIR/include/linux"
	printf 'VERSION = 4\nPATCHLEVEL = 19\n' >"$KERNEL_DIR/Makefile"
	printf '#define SUSFS_VERSION "v1.5.5"\n' >"$kp/include/linux/susfs.h"
	: >"$kp/fs/susfs.c"
	printf '%s\n' '--- a/target' '+++ b/target' '@@ -1 +1 @@' '-sm8250' '+local' >"$override"
	printf '%s\n' '--- a/target' '+++ b/target' '@@ -1 +1 @@' '-generic' '+upstream' >"$upstream"

	printf 'sm8250\n' >"$KERNEL_DIR/target"
	assert_ok "SUSFS local override" run_susfs_fixture
	assert_contains "$KERNEL_DIR/target" '^local$' "SUSFS local result"
	printf 'generic\n' >"$KERNEL_DIR/target"
	assert_ok "SUSFS upstream fallback" run_susfs_fixture
	assert_contains "$KERNEL_DIR/target" '^upstream$' "SUSFS upstream result"
	printf 'unknown\n' >"$KERNEL_DIR/target"
	assert_fail "SUSFS both patches rejected" run_susfs_fixture
	assert_contains "$KERNEL_DIR/target" '^unknown$' "SUSFS no partial patch"

	# Simulate a failed write even when the tests run as root.
	local rc=0
	(
		apply_patch() { echo "$1" >>"$WORKSPACE/attempts"; return 2; }
		run_susfs_fixture
	) || rc=$?
	assert_eq "$rc" 1 "SUSFS aborts on write error"
	assert_eq "$(cat "$WORKSPACE/attempts")" "$override" "SUSFS no retry after write error"

	local ksu="$KERNEL_DIR/$KSU_DIR" ref
	KSU_VARIANT=kernelsu-next
	KSU_SUSFS_BUNDLED_REFS=-
	mkdir -p "$ksu/kernel/compat" "$ksu/kernel/hook" "$ksu/kernel/supercall" "$kp/KernelSU"
	: >"$ksu/kernel/compat/kernel_compat.c"
	: >"$ksu/kernel/hook/lsm_hooks.c"
	: >"$ksu/kernel/supercall/dispatch.c"
	cp "$override" "$REPO_ROOT/patches/susfs/10_enable_susfs_for_ksu-legacy.patch"
	cp "$upstream" "$kp/KernelSU/10_enable_susfs_for_ksu.patch"
	for ref in legacy e5f5ec99; do
		KSU_REF_RESOLVED=$ref
		printf 'generic\n' >"$KERNEL_DIR/target"
		printf 'sm8250\n' >"$ksu/target"
		assert_ok "SUSFS legacy port for $ref" run_susfs_fixture
		assert_contains "$ksu/target" '^local$' "SUSFS legacy result for $ref"
	done

	printf '#define SUSFS_VERSION "v2.4.0"\n' >"$kp/include/linux/susfs.h"
	printf 'generic\n' >"$KERNEL_DIR/target"
	assert_fail "SUSFS legacy rejects incompatible API" run_susfs_fixture
	assert_contains "$KERNEL_DIR/target" '^generic$' "version check before kernel patch"
	assert_contains "$KERNEL_DIR/include/linux/susfs.h" 'v1\.5\.5' "version check before copy"

	KSU_REF_RESOLVED=dev
	rm "$ksu/kernel/compat/kernel_compat.c"
	printf 'generic\n' >"$ksu/target"
	assert_ok "SUSFS dev keeps upstream patches" run_susfs_fixture
	assert_contains "$ksu/target" '^upstream$' "SUSFS dev result"
	assert_not_contains "$WORKSPACE/susfs.log" 'sm8250' "SUSFS v2 bypasses local 50 patch"
}

test_patches() {
	info "Testing scripts/patches.sh & build config verification"

	local kdir="${TMP_ROOT}/fake_kernel"
	local ws="${TMP_ROOT}/fake_ws"
	mkdir -p "${kdir}/fs" "${kdir}/kernel/cgroup" "${kdir}/KernelSU/kernel" "${kdir}/arch/arm64/configs" "$ws"
	printf 'VERSION = 4\nPATCHLEVEL = 19\n' >"${kdir}/Makefile"

	export WORKSPACE="$ws"
	export KERNEL_DIR="$kdir"
	export KSU_DIR="KernelSU"

	# shellcheck source=scripts/patches.sh
	. "${REPO_ROOT}/scripts/patches.sh"

	assert_eq "$(susfs_branch_for 4.19)" "kernel-4.19" "susfs_branch_for 4.19"
	assert_eq "$(susfs_branch_for 6.6)" "gki-android15-6.6" "susfs_branch_for 6.6"
	test_susfs_patches

	# Verify susfs_is_bundled falls back to Kconfig even when KSU_SUSFS_BUNDLED_REFS="-"
	printf 'config KSU_SUSFS\n\tbool "SUSFS"\n' >"${kdir}/KernelSU/kernel/Kconfig"
	KSU_SUSFS_BUNDLED_REFS="-"
	KSU_REF_RESOLVED="main"
	assert_ok "susfs_is_bundled Kconfig fallback" susfs_is_bundled

	# Verify susfs_defconfig handles digits and skips string/int types
	cat >"${kdir}/KernelSU/kernel/Kconfig" <<'EOF'
config KSU_SUSFS
	bool "SUSFS"

config KSU_SUSFS_V2_CHECK
	bool "digit check"

config KSU_SUSFS_CUSTOM_STR
	string "should not be =y"

config KSU_SUSFS_ENABLE_LOG
	bool "enable log"

config KSU_SUSFS_SUS_SU
	bool "legacy sus_su"
EOF
	local dc="${kdir}/arch/arm64/configs/test_defconfig"
	: >"$dc"
	SUSFS_DISABLE_LOG=true
	susfs_defconfig "$dc" >/dev/null 2>&1
	assert_contains "$dc" '^CONFIG_KSU_SUSFS=y$' "susfs bool enabled"
	assert_contains "$dc" '^CONFIG_KSU_SUSFS_V2_CHECK=y$' "susfs digit symbol enabled"
	assert_not_contains "$dc" 'CONFIG_KSU_SUSFS_CUSTOM_STR' "susfs string skipped"
	assert_contains "$dc" '^# CONFIG_KSU_SUSFS_ENABLE_LOG is not set$' "susfs disable log"
	assert_contains "$dc" '^# CONFIG_KSU_SUSFS_SUS_SU is not set$' "susfs sus_su disabled"

	# Verify path_umount_apply on 4.19 fixture + fs/internal.h + idempotency
	cat >"${kdir}/fs/namespace.c" <<'EOF'
static int do_umount(struct mount *mnt, int flags) { return 0; }
/*
 * Now umount can handle mount points as well as block devices.
 */
SYSCALL_DEFINE2(umount, char __user *, name, int, flags) { return 0; }
EOF
	printf '#ifndef _FS_INTERNAL_H\n#define _FS_INTERNAL_H\nextern int may_mount(void);\n#endif\n' >"${kdir}/fs/internal.h"
	path_umount_apply >/dev/null 2>&1
	assert_contains "${kdir}/fs/namespace.c" '^int path_umount\(' "path_umount inserted"
	assert_contains "${kdir}/fs/internal.h" 'extern int path_umount\(' "path_umount prototype in internal.h"
	path_umount_apply >/dev/null 2>&1

	# Verify container cgroup patch & idempotency
	cat >"${kdir}/kernel/cgroup/cgroup.c" <<'EOF'
static int cgroup_add_file(struct cgroup_subsys_state *css, struct cgroup *cgrp,
			   struct cftype *cft)
{
	struct kernfs_node *kn;
	kn = __kernfs_create_file(cgrp->kn, "test", 0644, 0, NULL, NULL);
	if (IS_ERR(kn))
		return PTR_ERR(kn);
	return 0;
}
EOF
	container_cgroup_patch_apply >/dev/null 2>&1
	assert_contains "${kdir}/kernel/cgroup/cgroup.c" 'CGRP_ROOT_NOPREFIX' "container cgroup patch applied"
	assert_contains "${kdir}/kernel/cgroup/cgroup.c" 'kernfs_create_link' "container cgroup kernfs_create_link"
	container_cgroup_patch_apply >/dev/null 2>&1

	# Verify independent LXC defconfig
	local lxc_dc="${TMP_ROOT}/lxc_defconfig"
	printf 'CONFIG_ANDROID_PARANOID_NETWORK=y\nCONFIG_RT_GROUP_SCHED=y\n' >"$lxc_dc"
	lxc_defconfig "$lxc_dc" >/dev/null 2>&1
	assert_contains "$lxc_dc" '^# CONFIG_ANDROID_PARANOID_NETWORK is not set$' "lxc paranoid net disabled"
	assert_contains "$lxc_dc" '^CONFIG_NAMESPACES=y$' "lxc namespaces enabled"
	assert_contains "$lxc_dc" '^CONFIG_UNIX98_PTYS=y$' "lxc UNIX98_PTYS enabled"
	assert_contains "$lxc_dc" '^CONFIG_CHECKPOINT_RESTORE=y$' "lxc CHECKPOINT_RESTORE enabled"
	assert_not_contains "$lxc_dc" '^CONFIG_OVERLAY_FS=y$' "lxc does not force OVERLAY_FS"
	assert_not_contains "$lxc_dc" '^CONFIG_IP_VS=y$' "lxc does not force IP_VS"
	assert_contains "$lxc_dc" '^CONFIG_RT_GROUP_SCHED=y$' "lxc RT_GROUP_SCHED untouched"

	# Verify independent Docker defconfig
	local docker_dc="${TMP_ROOT}/docker_defconfig"
	printf 'CONFIG_ANDROID_PARANOID_NETWORK=y\nCONFIG_RT_GROUP_SCHED=y\n' >"$docker_dc"
	docker_defconfig "$docker_dc" >/dev/null 2>&1
	assert_contains "$docker_dc" '^# CONFIG_ANDROID_PARANOID_NETWORK is not set$' "docker paranoid net disabled"
	assert_contains "$docker_dc" '^CONFIG_NAMESPACES=y$' "docker namespaces enabled"
	assert_contains "$docker_dc" '^CONFIG_OVERLAY_FS=y$' "docker OVERLAY_FS enabled"
	assert_contains "$docker_dc" '^CONFIG_BRIDGE_NETFILTER=y$' "docker BRIDGE_NETFILTER enabled"
	assert_contains "$docker_dc" '^CONFIG_IP_VS=y$' "docker IP_VS enabled"
	assert_not_contains "$docker_dc" '^CONFIG_CHECKPOINT_RESTORE=y$' "docker does not force CHECKPOINT_RESTORE"
	assert_not_contains "$docker_dc" '^CONFIG_FUSE_FS=y$' "docker does not force FUSE_FS"
	assert_contains "$docker_dc" '^CONFIG_RT_GROUP_SCHED=y$' "docker RT_GROUP_SCHED untouched"

	# Verify verify_effective_config in LXC-only, Docker-only, both, and failure modes
	# shellcheck source=scripts/build.sh
	. "${REPO_ROOT}/scripts/build.sh"
	KSU_VARIANT=none
	ENABLE_SUSFS=false
	ENABLE_KPM=false
	ENABLE_BBG=false
	ADD_OVERLAYFS_CONFIG=false

	ENABLE_LXC=true
	ENABLE_DOCKER=false
	assert_ok "verify_effective_config LXC only" verify_effective_config "$lxc_dc" >/dev/null 2>&1

	ENABLE_LXC=false
	ENABLE_DOCKER=true
	assert_ok "verify_effective_config Docker only" verify_effective_config "$docker_dc" >/dev/null 2>&1
	assert_fail "verify_effective_config Docker rejects LXC-only defconfig" verify_effective_config "$lxc_dc"

	local both_dc="${TMP_ROOT}/both_defconfig"
	cp "$lxc_dc" "$both_dc"
	docker_defconfig "$both_dc" >/dev/null 2>&1
	ENABLE_LXC=true
	ENABLE_DOCKER=true
	assert_ok "verify_effective_config LXC + Docker" verify_effective_config "$both_dc" >/dev/null 2>&1

	local bad_dotcfg="${TMP_ROOT}/bad_dotconfig"
	printf 'CONFIG_NAMESPACES=y\n' >"$bad_dotcfg"
	assert_fail "verify_effective_config missing container symbols" verify_effective_config "$bad_dotcfg"

	# Verify custom_patches_apply pre and post order
	local cp_dir="${TMP_ROOT}/custom_patches"
	mkdir -p "${cp_dir}/pre" "${cp_dir}/post"
	printf 'init\n' >"${kdir}/custom_target.txt"
	cat >"${cp_dir}/pre/01.patch" <<'EOF'
--- a/custom_target.txt
+++ b/custom_target.txt
@@ -1 +1 @@
-init
+step_pre
EOF
	cat >"${cp_dir}/02.patch" <<'EOF'
--- a/custom_target.txt
+++ b/custom_target.txt
@@ -1 +1 @@
-step_pre
+step_root
EOF
	cat >"${cp_dir}/post/03.patch" <<'EOF'
--- a/custom_target.txt
+++ b/custom_target.txt
@@ -1 +1 @@
-step_root
+step_post
EOF
	CUSTOM_PATCH_DIR="$cp_dir"
	CUSTOM_PATCH_URLS=""
	custom_patches_apply pre >/dev/null 2>&1
	assert_contains "${kdir}/custom_target.txt" '^step_pre$' "custom patch pre"
	custom_patches_apply post >/dev/null 2>&1
	assert_contains "${kdir}/custom_target.txt" '^step_post$' "custom patch root + post"
}

# ================================================= kernelsu / toolchain / pkg ===
test_misc_modules() {
	info "Testing kernelsu, toolchain, build args, and package helpers"

	local kdir="${TMP_ROOT}/misc_kernel"
	local ws="${TMP_ROOT}/misc_ws"
	mkdir -p "${kdir}/KernelSU/kernel" "$ws"
	printf 'VERSION = 4\nPATCHLEVEL = 19\n' >"${kdir}/Makefile"
	printf 'config KSU_SYSCALL_HOOK\n\tbool "syscall"\nconfig KSU_KPROBES_HOOK\n\tbool "kprobes"\n' >"${kdir}/KernelSU/kernel/Kconfig"

	export KERNEL_DIR="$kdir"
	export WORKSPACE="$ws"
	export KSU_DIR="KernelSU"

	# shellcheck source=scripts/kernelsu.sh
	. "${REPO_ROOT}/scripts/kernelsu.sh"
	assert_eq "$(ksu_field sukisu-nova 1)" "https://github.com/SukiSU-Nova/SukiSU-Nova" "sukisu-nova registry repo"
	assert_eq "$(ksu_field sukisu-nova 6)" "builtin builtin-new" "sukisu-nova bundled susfs refs"
	assert_eq "$(ksu_manager_url sukisu-nova)" "https://github.com/SukiSU-Nova/SukiSU-Nova/releases" "sukisu-nova manager url"
	assert_eq "$(ksu_field rsuntk 2)" "master" "rsuntk setup ref is master"
	ksu_resolve_hook_mode "auto" "4.19" >/dev/null
	assert_eq "$KSU_HOOK_MODE_RESOLVED" "manual" "auto hook 4.19 -> manual"
	ksu_resolve_hook_mode "auto" "6.6" >/dev/null
	assert_eq "$KSU_HOOK_MODE_RESOLVED" "kprobes" "auto hook 6.6 -> kprobes"

	local hk_dc="${TMP_ROOT}/hk_defconfig"
	printf 'CONFIG_KSU_KPROBES_HOOK=y\n' >"$hk_dc"
	ksu_hook_configs "rsuntk" "manual" "$hk_dc" "4.19"
	assert_contains "$hk_dc" '^CONFIG_KSU_SYSCALL_HOOK=y$' "rsuntk manual KSU_SYSCALL_HOOK"
	assert_contains "$hk_dc" '^# CONFIG_KSU_KPROBES_HOOK is not set$' "rsuntk manual disables kprobes"

	# Toolchain find_bin_dir & is_git_url
	# shellcheck source=scripts/toolchain.sh
	. "${REPO_ROOT}/scripts/toolchain.sh"
	local tc_dir="${TMP_ROOT}/tc_nested/clang-r547379/bin"
	mkdir -p "$tc_dir"
	printf '#!/bin/sh\necho clang\n' >"${tc_dir}/clang"
	chmod +x "${tc_dir}/clang"
	assert_eq "$(find_bin_dir "${TMP_ROOT}/tc_nested" clang)" "$tc_dir" "find_bin_dir nested"
	assert_ok "is_git_url github" is_git_url "https://github.com/foo/clang"
	assert_fail "is_git_url release tar.gz" is_git_url "https://github.com/foo/clang/releases/download/v1/clang.tar.gz"

	# Build make_args quoted KCFLAGS & ARCH CROSS_COMPILE
	# shellcheck source=scripts/build.sh
	. "${REPO_ROOT}/scripts/build.sh"
	ARCH="arm64"
	USE_LLVM="true"
	GCC_64=""
	GCC_32=""
	CUSTOM_CMDS=""
	EXTRA_CMDS='KCFLAGS="-Wno-error=strict-prototypes -O2" LD=ld.lld'
	build_make_args
	assert_eq "${MAKE_ARGS[2]}" "KCFLAGS=-Wno-error=strict-prototypes -O2" "build_make_args quoted KCFLAGS"
	assert_eq "${MAKE_ARGS[5]}" "LLVM_IAS=1" "build_make_args LLVM_IAS"
	assert_eq "${MAKE_ARGS[6]}" "CROSS_COMPILE=aarch64-linux-gnu-" "build_make_args arm64 cross"

	ARCH="arm"
	build_make_args
	assert_eq "${MAKE_ARGS[6]}" "CROSS_COMPILE=arm-linux-gnueabi-" "build_make_args arm cross"

	# Package AnyKernel3 script generation + run_mkbootimg_with_fmt spaces in cmdline
	# shellcheck source=scripts/package.sh
	. "${REPO_ROOT}/scripts/package.sh"
	local ak_test="${TMP_ROOT}/ak_test"
	mkdir -p "$ak_test"
	DEVICE="wayne"
	KSU_NAME="ReSukiSU"
	KSU_VERSION_LABEL="v1.0"
	ak3_write_script "$ak_test" "gki"
	assert_contains "${ak_test}/anykernel.sh" '^IS_SLOT_DEVICE=auto;$' "AK3 uppercase IS_SLOT_DEVICE"
	assert_contains "${ak_test}/anykernel.sh" '^flash_boot;$' "AK3 gki uses flash_boot"
	assert_not_contains "${ak_test}/anykernel.sh" 'maguro' "AK3 no maguro"

	local mkboot_args_log="${TMP_ROOT}/mkboot_args.txt"
	local fake_mkboot="${TMP_ROOT}/fake_mkbootimg.py"
	cat >"$fake_mkboot" <<EOF
import sys
open(sys.argv[sys.argv.index("-o") + 1], "wb").write(b"BOOT")
with open("${mkboot_args_log}", "w") as f:
    for a in sys.argv[1:]:
        f.write(a + "\\n")
EOF
	run_mkbootimg_with_fmt "$fake_mkboot" "--header_version 2 --cmdline 'console=ttyMSM0,115200n8 androidboot.hardware=qcom'" "${TMP_ROOT}/out.img"
	assert_contains "$mkboot_args_log" '^console=ttyMSM0,115200n8 androidboot\.hardware=qcom$' "mkbootimg cmdline with spaces preserved"
}

test_lib
test_config
test_patches
test_misc_modules

echo ""
ok "Test summary: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ] || exit 1
