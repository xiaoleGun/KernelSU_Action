#!/usr/bin/env bash
# Package build output: AnyKernel3 flashable zip, optional boot image, and build manifest.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
BOOT_OUT="${KERNEL_DIR}/out/arch/${ARCH}/boot"
AK3="${WORKSPACE}/AnyKernel3"

ak3_resolve_mode() {
	local mode=${AK3_MODE:-auto}
	if [ "$mode" = "auto" ]; then
		local kver=${KERNEL_VERSION:-}
		if [ -z "$kver" ] && [ -f "${KERNEL_DIR}/Makefile" ]; then
			kver=$(kernel_version "$KERNEL_DIR" || echo "0.0")
		fi
		if [ -n "$kver" ] && ver_ge "$kver" "5.10"; then
			mode="gki"
		else
			mode="legacy"
		fi
	fi
	printf '%s' "$mode"
}

ak3_write_script() {
	local dest=$1 mode=$2
	local kstring="KernelSU Action (${DEVICE:-device} / ${KSU_NAME:-none} ${KSU_VERSION_LABEL:-})"

	local flash_block
	if [ "$mode" = "gki" ]; then
		flash_block=$'split_boot;\nflash_boot;'
	else
		flash_block=$'dump_boot;\nwrite_boot;'
	fi

	cat >"${dest}/anykernel.sh" <<EOF
### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers

properties() { '
kernel.string=${kstring}
do.devicecheck=0
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=
supported.versions=
'; }

BLOCK=auto;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

${flash_block}
EOF
	chmod 0755 "${dest}/anykernel.sh"
}

make_anykernel3() {
	if is_true "${DRY_RUN:-false}"; then
		info "dry-run mode active; skipping AnyKernel3 packaging"
		return 0
	fi

	group "Building AnyKernel3 package"
	rm -rf "$AK3"

	if is_true "${USE_CUSTOM_ANYKERNEL3:-false}"; then
		local src=${CUSTOM_ANYKERNEL3_SOURCE:?CUSTOM_ANYKERNEL3_SOURCE required}
		local clean_src=${src%%\?*}
		case "$clean_src" in
			*.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.tar.bz2 | *.tar)
				local ext="${clean_src##*/}"; ext="${ext#*.}"
				fetch "$src" "${WORKSPACE}/ak3.${ext}"
				extract_archive "${WORKSPACE}/ak3.${ext}" "$AK3"
				rm -f "${WORKSPACE}/ak3.${ext}" ;;
			*.zip)
				fetch "$src" "${WORKSPACE}/ak3.zip"
				extract_archive "${WORKSPACE}/ak3.zip" "$AK3"
				rm -f "${WORKSPACE}/ak3.zip" ;;
			*.git | *github.com/* | *gitlab.com/* | *codeberg.org/*)
				git_clone_ref "$src" "${CUSTOM_ANYKERNEL3_BRANCH:-}" "$AK3" ;;
			*)
				fetch "$src" "${WORKSPACE}/ak3.zip"
				extract_archive "${WORKSPACE}/ak3.zip" "$AK3"
				rm -f "${WORKSPACE}/ak3.zip" ;;
		esac
	else
		git_clone_ref "https://github.com/osm0sis/AnyKernel3" "" "$AK3"
		# Remove upstream Maguro sample payload and emit a clean, mode-aware script.
		rm -rf "${AK3}/ramdisk" "${AK3}/patch"
		local mode
		mode=$(ak3_resolve_mode)
		ak3_write_script "$AK3" "$mode"
		info "generated AnyKernel3 script (mode: ${mode}, IS_SLOT_DEVICE=auto)"
	fi

	cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${AK3}/" \
		|| die "kernel image missing at ${BOOT_OUT}/${KERNEL_IMAGE_NAME}"
	if is_true "${CHECK_DTBO_IS_OK:-false}"; then
		cp "${BOOT_OUT}/dtbo.img" "${AK3}/"
	fi
	rm -rf "${AK3}/.git" "${AK3}/.github" "${AK3}/README.md"

	if command -v zip >/dev/null 2>&1; then
		local zip_name="AnyKernel3${LOCALVERSION:-}${UPLOADNAME:-}-${DEVICE:-kernel}-${BUILD_TIME:-build}.zip"
		local zip_path="${WORKSPACE}/${zip_name}"
		rm -f "$zip_path"
		( cd "$AK3" && zip -qr9 "$zip_path" . )
		export_env AK3_ZIP_PATH "$zip_path"
		ok "AnyKernel3 zip packed: ${zip_name} ($(du -h "$zip_path" | cut -f1))"
	fi

	ok "AnyKernel3 package assembled"
	endgroup
}

# Run mkbootimg.py with shell-parsed arguments from unpack_bootimg --format mkbootimg
# so quoted values such as `--cmdline 'foo bar'` are never word-split by bash.
run_mkbootimg_with_fmt() {
	local tool=$1 fmt=$2 out_img=$3
	python3 - "$tool" "$fmt" "$out_img" <<'PY'
import shlex, subprocess, sys
tool, fmt, out_img = sys.argv[1], sys.argv[2], sys.argv[3]
args = [sys.executable, tool, *shlex.split(fmt), "-o", out_img]
res = subprocess.run(args)
sys.exit(res.returncode)
PY
}

make_boot_image() {
	if is_true "${DRY_RUN:-false}"; then
		info "dry-run mode active; skipping boot image repack"
		return 0
	fi
	is_true "${BUILD_BOOT_IMG:-false}" || return 0
	group "Repacking boot image"

	local src=${SOURCE_BOOT_IMAGE:?SOURCE_BOOT_IMAGE required}
	local src_img="${WORKSPACE}/boot-source.img"
	if [ -f "$src" ]; then
		cp "$src" "$src_img"
	else
		fetch "$src" "$src_img"
	fi

	local backend=${BOOT_IMG_BACKEND:-auto}
	local tools="${WORKSPACE}/tools"

	if [ "$backend" = "magiskboot" ]; then
		local mb
		mb=$(command -v magiskboot || echo "${tools}/magiskboot")
		[ -x "$mb" ] || die "magiskboot executable not found"
		local work="${WORKSPACE}/magiskboot-work"
		rm -rf "$work"; mkdir -p "$work"
		cd "$work"
		cp "$src_img" boot.img
		"$mb" unpack -h boot.img || die "magiskboot unpack failed"
		cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" kernel \
			|| die "failed to copy ${KERNEL_IMAGE_NAME} into magiskboot workdir"
		"$mb" repack boot.img "${WORKSPACE}/boot.img" || die "magiskboot repack failed"
	else
		[ -f "${tools}/unpack_bootimg.py" ] && [ -f "${tools}/mkbootimg.py" ] \
			|| die "mkbootimg tools not found at ${tools}"

		cd "$WORKSPACE"
		local fmt
		fmt=$(python3 "${tools}/unpack_bootimg.py" --boot_img "$src_img" --format mkbootimg) \
			|| die "failed to read the source boot image"
		info "source boot image args: ${fmt}"

		rm -rf "${WORKSPACE}/out"
		python3 "${tools}/unpack_bootimg.py" --boot_img "$src_img" --out "${WORKSPACE}/out" >/dev/null \
			|| die "failed to unpack the source boot image"

		cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${WORKSPACE}/out/kernel" \
			|| die "could not stage the new kernel into the unpacked ramdisk"

		run_mkbootimg_with_fmt "${tools}/mkbootimg.py" "$fmt" "${WORKSPACE}/boot.img" \
			|| die "mkbootimg failed"
	fi

	[ -s "${WORKSPACE}/boot.img" ] || die "boot.img was not produced"

	ok "boot.img built ($(du -h "${WORKSPACE}/boot.img" | cut -f1))"
	export_env MAKE_BOOT_IMAGE_IS_OK true
	endgroup
}

write_manifest() {
	if is_true "${DRY_RUN:-false}"; then
		return 0
	fi
	local meta_dir="${WORKSPACE}/meta"
	mkdir -p "$meta_dir"

	if [ -f "${WORKSPACE}/diagnostics/defconfig.diff" ]; then
		cp "${WORKSPACE}/diagnostics/defconfig.diff" "${meta_dir}/defconfig.diff"
	fi

	: >"${meta_dir}/SHA256SUMS"
	local f
	for f in "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${BOOT_OUT}/dtbo.img" "${WORKSPACE}/boot.img" "${AK3_ZIP_PATH:-}"; do
		[ -n "$f" ] && [ -f "$f" ] || continue
		printf '%s  %s\n' "$(sha256_file "$f")" "$(basename "$f")" >>"${meta_dir}/SHA256SUMS"
	done

	python3 - "${meta_dir}/build-manifest.json" <<'PY'
import json, os, sys
data = {
    "device": os.environ.get("DEVICE", ""),
    "arch": os.environ.get("ARCH", ""),
    "kernel_source": os.environ.get("KERNEL_SOURCE", ""),
    "kernel_branch": os.environ.get("KERNEL_SOURCE_BRANCH", ""),
    "kernel_commit": os.environ.get("KERNEL_COMMIT_SHA", ""),
    "kernel_version": os.environ.get("KERNEL_VERSION", ""),
    "kernel_release": os.environ.get("KERNEL_RELEASE", ""),
    "ksu_variant": os.environ.get("KSU_VARIANT", ""),
    "ksu_name": os.environ.get("KSU_NAME", "none"),
    "ksu_version": os.environ.get("KSU_VERSION_LABEL", ""),
    "ksu_manager_url": os.environ.get("KSU_MANAGER_URL", ""),
    "hook_mode": os.environ.get("KSU_HOOK_MODE_RESOLVED", ""),
    "susfs_enabled": os.environ.get("ENABLE_SUSFS", "false"),
    "susfs_version": os.environ.get("SUSFS_VERSION", ""),
    "bbg_enabled": os.environ.get("ENABLE_BBG", "false"),
    "lxc_enabled": os.environ.get("ENABLE_LXC", "false"),
    "docker_enabled": os.environ.get("ENABLE_DOCKER", "false"),
    "kpm_enabled": os.environ.get("ENABLE_KPM", "false"),
    "lto_mode": os.environ.get("LTO_MODE", "default"),
    "build_time": os.environ.get("BUILD_TIME", ""),
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
	ok "wrote build manifest and SHA256SUMS in meta/"
}

write_summary() {
	if is_true "${DRY_RUN:-false}"; then
		return 0
	fi
	summary ""
	summary "### Build artifacts"
	summary ""
	summary "| Artifact | Size |"
	summary "| --- | --- |"
	local f
	for f in "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${BOOT_OUT}/dtbo.img" "${WORKSPACE}/boot.img" "${AK3_ZIP_PATH:-}"; do
		[ -n "$f" ] && [ -f "$f" ] && summary "| \`$(basename "$f")\` | $(du -h "$f" | cut -f1) |"
	done
	[ -d "$AK3" ] && summary "| \`AnyKernel3\` (dir) | $(du -sh "$AK3" | cut -f1) |"
	summary ""
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		anykernel3) make_anykernel3 ;;
		bootimg)    make_boot_image ;;
		manifest)   write_manifest ;;
		all)        make_anykernel3; make_boot_image; write_manifest; write_summary ;;
		*) die "unknown package step '$1'" ;;
	esac
fi
