#!/usr/bin/env bash
# Kernel source patching: SUSFS, path_umount backport, hide_stuff, manual hooks,
# Baseband-guard, LXC & Docker cgroup compatibility, and custom patch queues.
#
# Everything here is idempotent and version-aware. Each step is skipped with a
# clear message when it is unnecessary (feature already present) rather than
# failing, because these trees are frequently already partially patched.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
# Resolved from this file's location, not $PWD -- several helpers below run
# with the working directory changed into the kernel tree.
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Optional patches may fall back only when the preflight rejected the diff.
# A write error can leave a partially patched tree, so stop in the caller.
try_kernel_patch() {
	if ( cd "$KERNEL_DIR" || exit 2; apply_patch "$1" 1 ); then
		return 0
	elif [ "$?" -eq 1 ]; then
		return 1
	fi
	die "error applying $1 in $KERNEL_DIR; refusing to continue"
}

# ====================================================================== SUSFS

# susfs_branch_for KVER -- map a kernel version onto a susfs4ksu branch.
#
# susfs4ksu is branched per kernel version. The GKI branches are named after
# the Android release they ship with; where a kernel version spans two Android
# releases (5.10 -> android12/android13, 5.15 -> android13/android14) we pick
# the older, which is the one the vast majority of trees are based on.
# Override with SUSFS_BRANCH when that guess is wrong.
susfs_branch_for() {
	case "$1" in
		4.9)  echo "kernel-4.9" ;;
		4.14) echo "kernel-4.14" ;;
		4.19) echo "kernel-4.19" ;;
		5.4)  echo "kernel-5.4" ;;
		5.10) echo "gki-android12-5.10" ;;
		5.15) echo "gki-android13-5.15" ;;
		6.1)  echo "gki-android14-6.1" ;;
		6.6)  echo "gki-android15-6.6" ;;
		6.12) echo "gki-android16-6.12" ;;
		*)    echo "" ;;
	esac
}

# setup.sh also accepts tags and commit IDs. Identify the modular legacy
# layout by files touched by the port, which are absent from the dev tree.
susfs_next_legacy() {
	local dir=$1 ref=${KSU_REF_RESOLVED:-${KSU_REF:-}}
	[ "${KSU_VARIANT:-}" = "kernelsu-next" ] || return 1
	[ "$ref" = "legacy" ] || {
		[ -f "$dir/kernel/compat/kernel_compat.c" ] &&
		[ -f "$dir/kernel/hook/lsm_hooks.c" ] &&
		[ -f "$dir/kernel/supercall/dispatch.c" ]
	}
}

susfs_apply() {
	local repo=${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}
	local branch=${SUSFS_BRANCH:-auto}
	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version from ${KERNEL_DIR}/Makefile"

	group "Applying SUSFS"

	if [ "$branch" = "auto" ]; then
		branch=$(susfs_branch_for "$kver")
		[ -n "$branch" ] || die "no susfs4ksu branch is known for kernel ${kver}; set SUSFS_BRANCH explicitly.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"
		info "kernel ${kver} -> susfs branch '${branch}'"
	fi

	ref_exists "$repo" "$branch" \
		|| die "susfs4ksu has no branch '${branch}'.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"

	local susfs_dir="${WORKSPACE}/susfs4ksu"
	git_clone_ref "$repo" "$branch" "$susfs_dir"

	local kp="${susfs_dir}/kernel_patches"
	[ -d "$kp" ] || die "unexpected susfs4ksu layout: ${kp} missing"

	# Check the ABI before copying files or modifying either source tree.
	local sv ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}" bundled=false
	local ksu_patch="${kp}/KernelSU/10_enable_susfs_for_ksu.patch"
	[ -f "$kp/fs/susfs.c" ] && [ -f "$kp/include/linux/susfs.h" ] \
		|| die "missing SUSFS sources in $kp"
	sv=$(sed -nE 's/.*SUSFS_VERSION[[:space:]]+"([^"]+)".*/\1/p' \
		"$kp/include/linux/susfs.h" | head -n1)
	if susfs_is_bundled; then
		bundled=true
	elif [ -d "$ksu_dir" ] && susfs_next_legacy "$ksu_dir"; then
		[ "${sv#v}" = "1.5.5" ] \
			|| die "KernelSU-Next legacy requires SUSFS v1.5.5 for the local port; $branch provides ${sv:-an unknown version}"
		ksu_patch="$REPO_ROOT/patches/susfs/10_enable_susfs_for_ksu-legacy.patch"
		[ -f "$ksu_patch" ] || die "missing KernelSU-Next legacy patch: $ksu_patch"
		info "using local SUSFS KernelSU patch override: $ksu_patch"
	fi

	# 1. Drop in the SUSFS sources. The non-GKI branches carry sus_su.c too.
	info "copying SUSFS sources into the kernel tree"
	cp -v "${kp}/fs/"*.c "${KERNEL_DIR}/fs/" || die "failed to copy SUSFS sources"
	cp -v "${kp}/include/linux/"*.h "${KERNEL_DIR}/include/linux/" || die "failed to copy SUSFS headers"

	# 2. Patch the kernel itself.
	local kernel_patch="${kp}/50_add_susfs_in_${branch}.patch"
	# Local override: sm8250 4.19 kernels need extra fixes on top of the
	# upstream kernel-4.19 patch (see patches/susfs/).
	local local_kernel_patch="$REPO_ROOT/patches/susfs/50_add_susfs_in_kernel-4.19-sm8250.patch"
	local applied=0
	if [ "$kver" = "4.19" ] && [ "$branch" = "kernel-4.19" ] &&
	   [ "${sv#v}" = "1.5.5" ] && [ -f "$local_kernel_patch" ]; then
		info "trying local SUSFS kernel patch override: $local_kernel_patch"
		if try_kernel_patch "$local_kernel_patch"; then
			applied=1
		else
			warn "local SUSFS kernel patch override did not apply; falling back to the upstream ${branch} patch"
		fi
	fi
	if [ "$applied" -eq 0 ]; then
		[ -f "$kernel_patch" ] || {
			# Fall back to whatever 50_* patch the branch actually ships.
			kernel_patch=$(find "$kp" -maxdepth 1 -name '50_add_susfs_in_*.patch' | head -n1)
		}
		[ -n "$kernel_patch" ] && [ -f "$kernel_patch" ] \
			|| die "no 50_add_susfs_in_*.patch found in ${kp}"

		try_kernel_patch "$kernel_patch" \
			|| die "the SUSFS kernel patch did not apply cleanly.
       This usually means SUSFS_BRANCH does not match your kernel. Detected
       kernel ${kver}, used branch '${branch}'."
	fi

	# 3. Patch the KernelSU side -- but only when the variant does not already
	#    ship SUSFS support. SukiSU-Nova's 'builtin' branch, for instance,
	#    declares CONFIG_KSU_SUSFS itself; applying the patch on top conflicts.
	if $bundled; then
		info "${KSU_NAME:-the selected variant} already bundles SUSFS at ref '${KSU_REF_RESOLVED:-}'; skipping 10_enable_susfs_for_ksu.patch"
	elif [ ! -d "$ksu_dir" ]; then
		warn "KernelSU directory ${ksu_dir} not found; skipping the KernelSU-side SUSFS patch"
	elif [ ! -f "$ksu_patch" ]; then
		warn "branch ${branch} ships no KernelSU/10_enable_susfs_for_ksu.patch; skipping"
	else
		( cd "$ksu_dir" && apply_patch "$ksu_patch" 1 ) || {
			warn "the KernelSU-side SUSFS patch did not apply."
			warn "susfs4ksu's non-GKI branches were last updated in early 2025 and still"
			warn "target the old flat KernelSU layout; modern forks have since moved to a"
			warn "modular kernel/ tree. Try a variant/ref whose layout matches, or a fork"
			warn "that bundles SUSFS itself (e.g. KSU_VARIANT=sukisu-nova KSU_REF=builtin)."
			die "SUSFS integration failed"
		}
	fi

	# Record the SUSFS version for the build summary.
	export_env SUSFS_VERSION "${sv:-unknown}"
	export_env SUSFS_BRANCH_RESOLVED "$branch"
	ok "SUSFS ${sv:-?} applied from branch ${branch}"
	summary "| SUSFS | \`${sv:-unknown}\` (branch \`${branch}\`) |"
	endgroup
}

# Does the selected variant+ref already contain SUSFS?
susfs_is_bundled() {
	local bundled=${KSU_SUSFS_BUNDLED_REFS:--} ref=${KSU_REF_RESOLVED:-}
	if [ "$bundled" != "-" ]; then
		local r
		for r in $bundled; do
			[ "$r" = "$ref" ] && return 0
		done
	fi
	# Fall back to inspecting the tree, which is authoritative even for
	# variants whose registry lists '-' (custom branches/forks).
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	[ -d "$ksu_dir" ] && grep -rqsE 'CONFIG_KSU_SUSFS|^[[:space:]]*config[[:space:]]+KSU_SUSFS' \
		"${ksu_dir}/kernel/Kconfig" "${ksu_dir}/Kconfig" 2>/dev/null
}

susfs_defconfig() {
	local defconfig=$1
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"

	# Discover boolean/tristate KSU_SUSFS_* symbols directly from the patched
	# Kconfig files, skipping string/int/hex options so we never emit `=y` for
	# non-boolean settings.
	local syms
	syms=$(python3 - "$ksu_dir" "${KERNEL_DIR}/fs/Kconfig" "${KERNEL_DIR}/drivers/kernelsu" <<'PY'
import os, re, sys

files = []
for p in sys.argv[1:]:
    if os.path.isfile(p):
        files.append(p)
    elif os.path.isdir(p):
        for root, _, names in os.walk(p):
            for n in names:
                if n.startswith("Kconfig"):
                    files.append(os.path.join(root, n))

sym_re = re.compile(r'^\s*(?:menu)?config\s+(KSU_SUSFS[A-Z0-9_]*)\b')
type_re = re.compile(r'^\s*(bool|tristate|def_bool|def_tristate|string|int|hex)\b')
top_re = re.compile(r'^\s*(menuconfig|config|menu|endmenu|choice|endchoice|if|endif|source|comment)\b')

found = {}
for path in files:
    try:
        with open(path, 'r', encoding='utf-8', errors='ignore') as f:
            lines = f.readlines()
    except OSError:
        continue
    cur = None
    cur_type = 'bool'
    for line in lines:
        m = sym_re.match(line)
        if m:
            if cur is not None:
                found.setdefault(cur, cur_type)
            cur = m.group(1)
            cur_type = 'bool'
            continue
        if cur is not None:
            if top_re.match(line):
                found.setdefault(cur, cur_type)
                cur = None
                continue
            tm = type_re.match(line)
            if tm:
                cur_type = tm.group(1)
    if cur is not None:
        found.setdefault(cur, cur_type)

for k in sorted(found):
    if found[k] in ('bool', 'tristate', 'def_bool', 'def_tristate'):
        print(k)
PY
)

	if [ -z "$syms" ]; then
		die "found no KSU_SUSFS Kconfig symbols to enable.
       The SUSFS sources are in the tree but nothing declares its options, so
       the feature would silently compile out and you would ship a kernel that
       looks patched but hides nothing. Check that the KernelSU-side patch
       applied, or pick a variant that bundles SUSFS."
	fi

	local s enabled=0
	for s in $syms; do
		case "$s" in
			# sus_su is the legacy in-kernel su backend, superseded by the
			# manager; overlayfs hiding conflicts with magic mount. Both are
			# off in the reference builds.
			KSU_SUSFS_SUS_SU | KSU_SUSFS_SUS_OVERLAYFS)
				kconf_disable "$defconfig" "CONFIG_${s}" ;;
			KSU_SUSFS_ENABLE_LOG)
				if is_true "${SUSFS_DISABLE_LOG:-false}"; then
					kconf_disable "$defconfig" "CONFIG_${s}"
				else
					kconf_enable "$defconfig" "CONFIG_${s}"
					enabled=$((enabled + 1))
				fi ;;
			*)
				kconf_enable "$defconfig" "CONFIG_${s}"; enabled=$((enabled + 1)) ;;
		esac
	done
	ok "enabled ${enabled} SUSFS options discovered from Kconfig"
	debug "SUSFS symbols: $(printf '%s' "$syms" | tr '\n' ' ')"
}

# =============================================================== path_umount

# path_umount() landed upstream in Linux 5.9. KernelSU uses it to unmount its
# own overlays before handing control to an app that is checking for root, so
# on older trees it has to be backported or module unmounting silently no-ops.
path_umount_apply() {
	local ns="${KERNEL_DIR}/fs/namespace.c"
	local internal_h="${KERNEL_DIR}/fs/internal.h"
	group "Backporting path_umount()"

	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version"

	if ver_ge "$kver" "5.9"; then
		info "kernel ${kver} already provides path_umount() upstream; nothing to do"
		endgroup; return 0
	fi
	[ -f "$ns" ] || die "fs/namespace.c not found"

	if grep -q '^int path_umount\|^static int path_umount' "$ns"; then
		info "path_umount() is already present in fs/namespace.c; nothing to do"
	else
		local anchor='Now umount can handle mount points as well as block devices'
		grep -q "$anchor" "$ns" \
			|| die "could not find the insertion point in fs/namespace.c; patch this kernel manually"

		local snippet
		snippet=$(mktemp)
		# 'can_umount' is a separate helper upstream; guard it in case a partial
		# backport already added it.
		if ! grep -q 'static int can_umount' "$ns"; then
			cat >>"$snippet" <<'EOF'
static int can_umount(const struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);

	if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
		return -EINVAL;
	if (!may_mount())
		return -EPERM;
	if (path->dentry != path->mnt->mnt_root)
		return -EINVAL;
	if (!check_mnt(mnt))
		return -EINVAL;
	if (mnt->mnt.mnt_flags & MNT_LOCKED) /* Check optimistically */
		return -EINVAL;
	if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
		return -EPERM;
	return 0;
}

EOF
		fi
		cat >>"$snippet" <<'EOF'
int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret;

	ret = can_umount(path, flags);
	if (!ret)
		ret = do_umount(mnt, flags);

	/* we mustn't call path_put() as that would clear mnt_expiry_mark */
	dput(path->dentry);
	mntput_noexpire(mnt);
	return ret;
}

EOF

		# Insert before the opening '/*' of the anchor comment block.
		local lineno start
		lineno=$(grep -n "$anchor" "$ns" | head -n1 | cut -d: -f1)
		start=$lineno
		while [ "$start" -gt 1 ] && ! sed -n "${start}p" "$ns" | grep -q '/\*'; do
			start=$((start - 1))
		done

		local tmp
		tmp=$(mktemp)
		head -n "$((start - 1))" "$ns" >"$tmp"
		cat "$snippet" >>"$tmp"
		tail -n "+${start}" "$ns" >>"$tmp"
		mv "$tmp" "$ns"
		rm -f "$snippet"

		grep -q '^int path_umount' "$ns" || die "path_umount() insertion failed"
		ok "path_umount() backported into fs/namespace.c (kernel ${kver})"
	fi

	# Declare prototype in fs/internal.h to satisfy -Werror=missing-prototypes.
	if [ -f "$internal_h" ] && ! grep -q 'path_umount' "$internal_h"; then
		python3 - "$internal_h" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, 'r', encoding='utf-8').read()
decl = 'extern int path_umount(struct path *path, int flags);\n'
idx = txt.rfind('#endif')
if idx != -1:
    txt = txt[:idx] + decl + txt[idx:]
else:
    txt = txt + '\n' + decl
open(p, 'w', encoding='utf-8').write(txt)
PY
		ok "declared path_umount() prototype in fs/internal.h"
	fi

	summary "| path_umount | backported (kernel ${kver}) |"
	endgroup
}

# ============================================================== extra patches

SUKISU_PATCH_REPO=${SUKISU_PATCH_REPO:-https://github.com/SukiSU-Nova/SukiSU_patch.git}

# Clone the shared patch/tool repo once, on demand.
sukisu_patch_dir() {
	local dir="${WORKSPACE}/SukiSU_patch"
	if [ ! -d "$dir" ]; then
		git_clone_ref "$SUKISU_PATCH_REPO" "" "$dir"
	fi
	printf '%s' "$dir"
}

# hide_stuff removes the most obvious KernelSU fingerprints from the build.
hide_stuff_apply() {
	group "Applying hide_stuff"
	local dir patch
	dir=$(sukisu_patch_dir)
	patch="${dir}/69_hide_stuff.patch"
	[ -f "$patch" ] || { warn "69_hide_stuff.patch not found in the patch repo; skipping"; endgroup; return 0; }
	try_kernel_patch "$patch" || warn "hide_stuff did not apply cleanly; continuing"
	endgroup
}

# Manual/syscall hook patches for pre-GKI trees, used when the fork expects the
# hooks to already exist in the kernel source rather than hooking via kprobes.
hooks_patch_apply() {
	local variant=${KSU_VARIANT:-none} kver
	kver=$(kernel_version "$KERNEL_DIR") || return 0

	group "Applying manual syscall hooks (kernel ${kver})"

	local patched=false

	# ReSukiSU publishes scope-minimised hook patches keyed by kernel version.
	if [ "$variant" = "resukisu" ]; then
		local dir="${WORKSPACE}/ReSukiSU_Patches"
		[ -d "$dir" ] || retry 3 git clone -q --depth=1 \
			https://github.com/ReSukiSU/ReSukiSU_Patches.git "$dir" || true
		local p="${dir}/scope-minimized/kernel-${kver}.patch"
		if [ -f "$p" ]; then
			if try_kernel_patch "$p"; then
				patched=true
			fi
		else
			info "ReSukiSU ships no scope-minimized patch for kernel ${kver}"
		fi
	fi

	# SukiSU's patch repo carries per-version hook patches too.
	if ! $patched && { [ "$variant" = "sukisu-nova" ] || [ "$variant" = "sukisu-ultra" ]; }; then
		local dir p
		dir=$(sukisu_patch_dir)
		for p in "${dir}/${kver}/"*hook*.patch "${dir}/hooks/syscall_hooks.patch"; do
			[ -f "$p" ] || continue
			if try_kernel_patch "$p"; then
				patched=true
				break
			fi
		done
	fi

	if ! $patched; then
		# Fall back to the in-repo sed script, which works for 4.9-5.4 trees.
		info "falling back to the bundled legacy hook script"
		( cd "$KERNEL_DIR" && bash "${REPO_ROOT}/patches/legacy_ksu_hooks.sh" )
	fi

	# Verify that manual hooks actually landed in fs/ rather than silently
	# passing on an unrecognized function signature.
	if ! grep -rqE 'ksu_handle_' "${KERNEL_DIR}/fs/" 2>/dev/null; then
		die "manual hook patching completed but no ksu_handle_* calls were found under fs/."
	fi
	if [ -f "${KERNEL_DIR}/fs/exec.c" ] && ! grep -qE 'ksu_handle_' "${KERNEL_DIR}/fs/exec.c"; then
		warn "fs/exec.c does not contain ksu_handle_* after hook patching; check manually"
	fi
	ok "manual syscall hooks verified in fs/"
	endgroup
}

# ============================================================= Baseband-guard

bbg_apply() {
	local repo=${BBG_REPO:-https://github.com/vc-teahouse/Baseband-guard.git}
	local ref=${BBG_REF:-main}

	group "Installing Baseband-guard"
	ref_exists "$repo" "$ref" || die "Baseband-guard ref '${ref}' does not exist in ${repo}"

	local bbg_dir="${WORKSPACE}/Baseband-guard"
	git_clone_ref "$repo" "$ref" "$bbg_dir"

	if [ -f "${bbg_dir}/setup.sh" ]; then
		( cd "$KERNEL_DIR" && bash "${bbg_dir}/setup.sh" ) \
			|| die "Baseband-guard setup.sh failed"
	else
		die "unexpected Baseband-guard layout: setup.sh missing in ${bbg_dir}"
	fi

	local sec_kconfig="${KERNEL_DIR}/security/Kconfig"
	if [ -f "$sec_kconfig" ] && ! grep -q 'baseband_guard' "$sec_kconfig"; then
		sed_i -E '/^[[:space:]]*config[[:space:]]+LSM$/,/^help$/{
			/^[[:space:]]*default[[:space:]]+/ {
				/baseband_guard/! s/selinux/selinux,baseband_guard/
			}
		}' "$sec_kconfig"
		if grep -q 'baseband_guard' "$sec_kconfig"; then
			ok "registered baseband_guard in security/Kconfig CONFIG_LSM defaults"
		else
			warn "could not auto-register baseband_guard in security/Kconfig; set CONFIG_LSM manually if needed"
		fi
	fi

	export_env BBG_STATUS "applied"
	ok "Baseband-guard installed (${ref})"
	summary "| Baseband-guard | applied (\`${ref}\`) |"
	endgroup
}

bbg_defconfig() {
	local defconfig=$1
	kconf_enable "$defconfig" CONFIG_BBG
}

# ================================================= Containers (LXC / Docker)

# Patch cgroup_add_file() so cgroup v1 mounted with noprefix still exposes
# subsystem-prefixed symlinks (e.g. cpu.shares, memory.limit_in_bytes) that
# Docker / runc / LXC expect on Android kernels.
container_cgroup_patch_apply() {
	group "Applying container cgroup symlink patch"
	local cgroup_c=""
	if [ -f "${KERNEL_DIR}/kernel/cgroup/cgroup.c" ]; then
		cgroup_c="${KERNEL_DIR}/kernel/cgroup/cgroup.c"
	elif [ -f "${KERNEL_DIR}/kernel/cgroup.c" ]; then
		cgroup_c="${KERNEL_DIR}/kernel/cgroup.c"
	else
		warn "cgroup.c not found in kernel tree; skipping container cgroup symlink patch"
		endgroup
		return 0
	fi

	if grep -q 'CGRP_ROOT_NOPREFIX' "$cgroup_c" && grep -q 'kernfs_create_link' "$cgroup_c"; then
		info "container cgroup symlink patch is already present in ${cgroup_c#${KERNEL_DIR}/}"
		export_env CONTAINER_CGROUP_PATCHED "true"
		endgroup
		return 0
	fi

	python3 - "$cgroup_c" <<'PY'
import re, sys

path = sys.argv[1]
txt = open(path, 'r', encoding='utf-8').read()

m = re.search(r'^[ \t]*(?:static\s+)?int\s+cgroup_add_file\s*\([^)]*\)\s*\{', txt, re.M)
if not m:
    sys.stderr.write(f"error: cgroup_add_file() not found in {path}\n")
    sys.exit(1)

brace_start = m.end() - 1
depth = 0
i = brace_start
in_str = None
in_line_comment = False
in_block_comment = False
n = len(txt)

while i < n:
    ch = txt[i]
    nxt = txt[i + 1] if i + 1 < n else ''
    if in_line_comment:
        if ch == '\n':
            in_line_comment = False
    elif in_block_comment:
        if ch == '*' and nxt == '/':
            in_block_comment = False
            i += 1
    elif in_str:
        if ch == '\\':
            i += 1
        elif ch == in_str:
            in_str = None
    else:
        if ch == '/' and nxt == '/':
            in_line_comment = True
            i += 1
        elif ch == '/' and nxt == '*':
            in_block_comment = True
            i += 1
        elif ch in ('"', "'"):
            in_str = ch
        elif ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                break
    i += 1

if depth != 0:
    sys.stderr.write(f"error: unbalanced braces in cgroup_add_file() in {path}\n")
    sys.exit(1)

body = txt[brace_start:i + 1]
if not re.search(r'\bkn\b', body):
    sys.stderr.write(f"error: expected kernfs_node variable 'kn' in cgroup_add_file() in {path}\n")
    sys.exit(1)

ret_matches = list(re.finditer(r'^[ \t]*return\s+0\s*;', body, re.M))
if not ret_matches:
    sys.stderr.write(f"error: 'return 0;' not found in cgroup_add_file() in {path}\n")
    sys.exit(1)

last_ret = ret_matches[-1]
snippet = (
    "\n#ifdef CONFIG_CPUSETS\n"
    "\tif (cft->ss && (cgrp->root->flags & CGRP_ROOT_NOPREFIX) && !(cft->flags & CFTYPE_NO_PREFIX)) {\n"
    "\t\tchar link_name[CGROUP_FILE_NAME_MAX];\n"
    "\t\tsnprintf(link_name, CGROUP_FILE_NAME_MAX, \"%s.%s\", cft->ss->name, cft->name);\n"
    "\t\tkernfs_create_link(cgrp->kn, link_name, kn);\n"
    "\t}\n"
    "#endif\n"
)

new_body = body[:last_ret.start()] + snippet + body[last_ret.start():]
txt = txt[:brace_start] + new_body + txt[i + 1:]
open(path, 'w', encoding='utf-8').write(txt)
PY

	export_env CONTAINER_CGROUP_PATCHED "true"
	ok "applied container cgroup symlink patch to ${cgroup_c#${KERNEL_DIR}/}"
	summary "| Container cgroup patch | applied (\`${cgroup_c#${KERNEL_DIR}/}\`) |"
	endgroup
}

# Shared base options for both LXC and Docker on Android kernels.
# Deliberately leaves CONFIG_RT_GROUP_SCHED untouched to preserve Android schedtune.
_container_common_defconfig() {
	local defconfig=$1
	kconf_set_many "$defconfig" \
		CONFIG_ANDROID_PARANOID_NETWORK=n \
		CONFIG_NAMESPACES=y \
		CONFIG_NET_NS=y \
		CONFIG_PID_NS=y \
		CONFIG_IPC_NS=y \
		CONFIG_UTS_NS=y \
		CONFIG_USER_NS=y \
		CONFIG_SYSVIPC=y \
		CONFIG_POSIX_MQUEUE=y \
		CONFIG_FHANDLE=y \
		CONFIG_SECCOMP=y \
		CONFIG_SECCOMP_FILTER=y \
		CONFIG_KEYS=y \
		CONFIG_DEVPTS_MULTIPLE_INSTANCES=y \
		CONFIG_CGROUPS=y \
		CONFIG_CGROUP_CPUACCT=y \
		CONFIG_CGROUP_DEVICE=y \
		CONFIG_CGROUP_FREEZER=y \
		CONFIG_CGROUP_SCHED=y \
		CONFIG_CGROUP_PIDS=y \
		CONFIG_CPUSETS=y \
		CONFIG_PROC_PID_CPUSET=y \
		CONFIG_MEMCG=y \
		CONFIG_MEMCG_SWAP=y \
		CONFIG_MEMCG_SWAP_ENABLED=y \
		CONFIG_BLK_CGROUP=y \
		CONFIG_CFS_BANDWIDTH=y \
		CONFIG_FAIR_GROUP_SCHED=y \
		CONFIG_TMPFS=y \
		CONFIG_TMPFS_POSIX_ACL=y \
		CONFIG_TMPFS_XATTR=y \
		CONFIG_EXT4_FS=y \
		CONFIG_EXT4_FS_POSIX_ACL=y \
		CONFIG_EXT4_FS_SECURITY=y \
		CONFIG_BLK_DEV_LOOP=y \
		CONFIG_NETFILTER=y \
		CONFIG_NETFILTER_ADVANCED=y \
		CONFIG_BRIDGE=y \
		CONFIG_VETH=y \
		CONFIG_MACVLAN=y \
		CONFIG_VLAN_8021Q=y \
		CONFIG_IP_NF_IPTABLES=y \
		CONFIG_IP_NF_FILTER=y \
		CONFIG_IP_NF_NAT=y \
		CONFIG_IP_NF_TARGET_MASQUERADE=y \
		CONFIG_NF_NAT=y \
		CONFIG_NF_NAT_IPV4=y \
		CONFIG_NF_NAT_NEEDED=y \
		CONFIG_NF_CONNTRACK=y \
		CONFIG_NF_CONNTRACK_IPV4=y \
		CONFIG_NF_CONNTRACK_IPV6=y
}

lxc_defconfig() {
	local defconfig=$1
	_container_common_defconfig "$defconfig"
	kconf_set_many "$defconfig" \
		CONFIG_UNIX98_PTYS=y \
		CONFIG_CHECKPOINT_RESTORE=y \
		CONFIG_MISC_FILESYSTEMS=y \
		CONFIG_FUSE_FS=y \
		CONFIG_NET_CLS_CGROUP=y \
		CONFIG_CGROUP_NET_PRIO=y \
		CONFIG_CGROUP_NET_CLASSID=y
	ok "applied LXC defconfig options"
}

docker_defconfig() {
	local defconfig=$1
	_container_common_defconfig "$defconfig"
	kconf_set_many "$defconfig" \
		CONFIG_OVERLAY_FS=y \
		CONFIG_OVERLAY_FS_REDIRECT_DIR=y \
		CONFIG_OVERLAY_FS_INDEX=y \
		CONFIG_BLK_DEV_DM=y \
		CONFIG_DM_THIN_PROVISIONING=y \
		CONFIG_BRIDGE_NETFILTER=y \
		CONFIG_IPVLAN=y \
		CONFIG_DUMMY=y \
		CONFIG_VXLAN=y \
		CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y \
		CONFIG_NETFILTER_XT_MATCH_CONNTRACK=y \
		CONFIG_NETFILTER_XT_MATCH_IPVS=y \
		CONFIG_NETFILTER_XT_MATCH_COMMENT=y \
		CONFIG_NETFILTER_XT_MATCH_MARK=y \
		CONFIG_NETFILTER_XT_MATCH_MULTIPORT=y \
		CONFIG_NETFILTER_XT_TARGET_MASQUERADE=y \
		CONFIG_IP_NF_MANGLE=y \
		CONFIG_IP_NF_RAW=y \
		CONFIG_IP6_NF_IPTABLES=y \
		CONFIG_IP6_NF_FILTER=y \
		CONFIG_IP6_NF_NAT=y \
		CONFIG_IP6_NF_TARGET_MASQUERADE=y \
		CONFIG_IP6_NF_MANGLE=y \
		CONFIG_IP_VS=y \
		CONFIG_IP_VS_NFCT=y \
		CONFIG_IP_VS_PROTO_TCP=y \
		CONFIG_IP_VS_PROTO_UDP=y \
		CONFIG_IP_VS_RR=y \
		CONFIG_NETFILTER_NETLINK=y \
		CONFIG_NF_TABLES=y \
		CONFIG_NF_TABLES_INET=y \
		CONFIG_NFT_NAT=y \
		CONFIG_NFT_MASQ=y \
		CONFIG_NFT_CT=y \
		CONFIG_NFT_COMPAT=y \
		CONFIG_CGROUP_BPF=y \
		CONFIG_CGROUP_PERF=y \
		CONFIG_NET_SCHED=y \
		CONFIG_NET_CLS_BPF=y
	ok "applied Docker defconfig options"
}

# ============================================================= Custom patches

_apply_patch_dir() {
	local dir=$1 applied=0 p
	[ -d "$dir" ] || return 0
	while IFS= read -r p; do
		[ -f "$p" ] || continue
		( cd "$KERNEL_DIR" && apply_patch "$p" 1 ) \
			|| die "custom patch failed: ${p}"
		applied=$((applied + 1))
	done < <(find "$dir" -maxdepth 1 -type f -name '*.patch' 2>/dev/null | sort)
	return 0
}

custom_patches_apply() {
	local stage=${1:-post}
	local dir=${CUSTOM_PATCH_DIR:-}
	local urls=${CUSTOM_PATCH_URLS:-}

	if [ -n "$dir" ]; then
		case "$dir" in
			/*) ;;
			*)  dir="${REPO_ROOT}/${dir}" ;;
		esac
		if [ ! -d "$dir" ]; then
			warn "CUSTOM_PATCH_DIR '${dir}' does not exist; skipping"
		else
			group "Applying custom patches (${stage})"
			if [ "$stage" = "pre" ]; then
				_apply_patch_dir "${dir}/pre"
			else
				_apply_patch_dir "$dir"
				_apply_patch_dir "${dir}/post"
			fi
			endgroup
		fi
	fi

	if [ "$stage" = "post" ] && [ -n "$urls" ]; then
		group "Applying custom patch URLs"
		local dl_dir="${WORKSPACE}/custom-patches"
		mkdir -p "$dl_dir"
		local u idx=0 fname
		for u in $(printf '%s' "$urls" | tr ',\n' '  '); do
			[ -n "$u" ] || continue
			idx=$((idx + 1))
			fname=$(printf '%02d-%s' "$idx" "$(basename "${u%%\?*}")")
			case "$fname" in *.patch|*.diff) ;; *) fname="${fname}.patch" ;; esac
			fetch "$u" "${dl_dir}/${fname}"
			( cd "$KERNEL_DIR" && apply_patch "${dl_dir}/${fname}" 1 ) \
				|| die "custom patch URL failed: ${u}"
		done
		endgroup
	fi
}

# ======================================================================== KPM

# SukiSU-Nova's Kernel Patch Module support needs a post-link step: the
# patch_linux tool rewrites the built Image and emits oImage.
kpm_patch_image() {
	local image=$1
	group "Applying KPM (patch_linux)"
	local dir tool
	dir=$(sukisu_patch_dir)
	tool="${dir}/kpm/patch_linux"
	[ -f "$tool" ] || die "kpm/patch_linux not found in ${SUKISU_PATCH_REPO}"
	chmod +x "$tool"
	( cd "$(dirname "$image")" && "$tool" "$(basename "$image")" ) \
		|| die "patch_linux failed"
	local out
	out="$(dirname "$image")/oImage"
	[ -f "$out" ] || die "patch_linux did not produce oImage"
	mv -f "$out" "$image"
	ok "KPM applied to $(basename "$image")"
	summary "| KPM | applied |"
	endgroup
}

# --------------------------------------------------------------------- main ---

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		susfs)        susfs_apply ;;
		path_umount)  path_umount_apply ;;
		hide_stuff)   hide_stuff_apply ;;
		hooks)        hooks_patch_apply ;;
		bbg)              bbg_apply ;;
		container_cgroup) container_cgroup_patch_apply ;;
		custom_pre)       custom_patches_apply pre ;;
		custom_post)      custom_patches_apply post ;;
		kpm)              kpm_patch_image "$2" ;;
		all)
			custom_patches_apply pre

			# Order matters and this is the tested one (4.19 + SukiSU builtin
			# + SUSFS 1.5.5, no rejects):
			#   path_umount and the hook patches both key off textual anchors
			#   in files that SUSFS later rewrites, so they go first.
			if is_true "${ENABLE_PATH_UMOUNT:-false}"; then path_umount_apply; fi

			# Driven by the *resolved* hook mode, not the raw setting, so that
			# KSU_HOOK_MODE=auto on a pre-GKI kernel still gets its hooks
			# patched in rather than only getting the Kconfig symbol set.
			if [ "${KSU_VARIANT:-none}" != "none" ] &&
			   [ "${KSU_HOOK_MODE_RESOLVED:-}" = "manual" ]; then
				hooks_patch_apply
			fi

			if is_true "${ENABLE_SUSFS:-false}";      then susfs_apply;      fi
			if is_true "${ENABLE_HIDE_STUFF:-false}"; then hide_stuff_apply; fi
			if is_true "${ENABLE_BBG:-false}";        then bbg_apply;        fi
			if { is_true "${ENABLE_LXC:-false}" || is_true "${ENABLE_DOCKER:-false}"; } &&
			   is_true "${ENABLE_CONTAINER_CGROUP_PATCH:-true}"; then
				container_cgroup_patch_apply
			fi

			custom_patches_apply post
			;;
		*) die "unknown patch step '$1'" ;;
	esac
fi
