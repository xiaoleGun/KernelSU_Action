#!/usr/bin/env bash
# Fetch the compiler toolchain and export the make flags that use it.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORKSPACE=${WORKSPACE:?WORKSPACE must be set}

CLANG_DIR="${WORKSPACE}/clang"
GCC64_DIR="${WORKSPACE}/gcc-64"
GCC32_DIR="${WORKSPACE}/gcc-32"

AOSP_CLANG_BASE="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86"

# Known-good AOSP clang branch/version pairs, verified 2026-07-27.
#
# This table exists because the AOSP prebuilt repo is a minefield: every
# kernel-build branch lists *every* clang version directory in its tree, but
# only the one or two it was actually cut for contain a real toolchain. The
# rest are either absent or contain nothing but a `.keep` placeholder, and the
# generated tarball for those downloads happily with HTTP 200 -- it is just a
# valid, ~165-byte, empty archive. So a typo'd version does not 404; it
# produces an empty clang/ directory and a baffling "clang: not found" later.
clang_known_good() {
	case "$1/$2" in
		main-kernel/r596125 | \
		main-kernel/r547379 | \
		main-kernel-2026/r584948c | \
		main-kernel-2025/r547379 | \
		main-kernel-2025/r536225 | \
		main-kernel-build-2024/r510928 | \
		main-kernel-build-2023/r498229b | \
		master-kernel-build-2022/r450784e | \
		master-kernel-build-2021/r416183b) return 0 ;;
		*) return 1 ;;
	esac
}

# find_bin_dir ROOT EXE -- locate the directory containing executable EXE.
# Many third-party toolchain archives unpack with an extra top-level folder
# (e.g. clang-r547379/bin/clang), so probe up to 4 levels deep.
find_bin_dir() {
	local root=$1 exe=$2
	[ -d "$root" ] || return 1
	if [ -x "${root}/bin/${exe}" ]; then
		printf '%s' "${root}/bin"
		return 0
	fi
	local hit
	hit=$(find "$root" -maxdepth 4 \( -type f -o -type l \) -name "$exe" 2>/dev/null \
		| while IFS= read -r p; do
			if [ -x "$p" ]; then
				printf '%s\n' "$p"
				break
			fi
		done)
	if [ -n "$hit" ]; then
		dirname "$hit"
		return 0
	fi
	return 1
}

# is_git_url URL -- true when URL looks like a git repository rather than an archive.
is_git_url() {
	local clean=${1%%\?*}
	case "$clean" in
		*.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.tar.bz2 | *.tar | *.zip)
			return 1 ;;
		*.git | git://* | ssh://*)
			return 0 ;;
		*github.com/* | *gitlab.com/* | *codeberg.org/* | *bitbucket.org/* | *googlesource.com/* | *git.kernel.org/*)
			return 0 ;;
		*)
			return 1 ;;
	esac
}

# fetch_toolchain_generic URL BRANCH DEST -- download/extract or clone a toolchain.
fetch_toolchain_generic() {
	local src=$1 branch=$2 dest=$3
	local clean_src=${src%%\?*}
	rm -rf "$dest"; mkdir -p "$dest"

	if is_git_url "$src"; then
		git_clone_ref "$src" "$branch" "$dest"
		return 0
	fi

	case "$clean_src" in
		*.tar.gz | *.tgz | *.tar.xz | *.tar.zst | *.tar.bz2 | *.tar)
			local ext="${clean_src##*/}"; ext="${ext#*.}"
			local tmp="${WORKSPACE}/tc-download.${ext}"
			fetch "$src" "$tmp"
			extract_archive "$tmp" "$dest"
			rm -f "$tmp" ;;
		*.zip | *)
			local tmp="${WORKSPACE}/tc-download.zip"
			fetch "$src" "$tmp"
			extract_archive "$tmp" "$dest"
			rm -f "$tmp" ;;
	esac
}

setup_clang() {
	if is_true "${USE_GCC_COMPILER:-false}"; then
		info "USE_GCC_COMPILER=true; skipping Clang setup"
		return 0
	fi

	local clang_bin=""
	if clang_bin=$(find_bin_dir "$CLANG_DIR" clang); then
		group "Reusing cached Clang"
		info "found existing clang at ${clang_bin}"
	else
		rm -rf "$CLANG_DIR"; mkdir -p "$CLANG_DIR"

		if is_true "${USE_CUSTOM_CLANG:-false}"; then
			group "Downloading custom Clang"
			local src=${CUSTOM_CLANG_SOURCE:?CUSTOM_CLANG_SOURCE required}
			fetch_toolchain_generic "$src" "${CUSTOM_CLANG_BRANCH:-}" "$CLANG_DIR"
		else
			group "Downloading AOSP Clang"
			local branch=${CLANG_BRANCH:-main-kernel-2025}
			local version=${CLANG_VERSION:-r547379}

			if ! clang_known_good "$branch" "$version"; then
				warn "clang ${version} on branch ${branch} is not in the verified-good table."
				warn "AOSP lists many version directories per branch but only populates a few;"
				warn "an unpopulated one downloads as a valid but EMPTY archive."
				warn "Verified pairs: main-kernel/r596125, main-kernel-2026/r584948c,"
				warn "main-kernel-2025/r547379, main-kernel-build-2024/r510928,"
				warn "master-kernel-build-2022/r450784e"
			fi

			fetch "${AOSP_CLANG_BASE}/+archive/refs/heads/${branch}/clang-${version}.tar.gz" \
				"${WORKSPACE}/clang.tar.gz"
			extract_archive "${WORKSPACE}/clang.tar.gz" "$CLANG_DIR"
			rm -f "${WORKSPACE}/clang.tar.gz"
		fi

		if ! clang_bin=$(find_bin_dir "$CLANG_DIR" clang); then
			local extracted
			extracted=$(find "$CLANG_DIR" -maxdepth 2 -mindepth 1 2>/dev/null | head -5 | tr '\n' ' ')
			die "no usable clang found under ${CLANG_DIR}.
       The archive extracted to: ${extracted:-<empty>}
       If this was an AOSP download, that branch/version pair is a placeholder
       with no toolchain in it. Pick a verified pair (see scripts/toolchain.sh)."
		fi
	fi

	local ver
	ver=$("${clang_bin}/clang" --version | head -n1)
	ok "clang ready: ${ver}"
	export_env CLANG_PATH "$clang_bin"
	summary "| Compiler | \`${ver}\` |"
	endgroup
}

# AOSP's GCC 4.9 prebuilts are still the binutils of choice for pre-5.x trees
# that cannot yet use LLVM's integrated assembler.
setup_gcc() {
	local gcc_tag=${AOSP_GCC_TAG:-android-12.1.0_r27}

	if is_true "${USE_CUSTOM_GCC_64:-false}"; then
		group "Setting up custom GCC (arm64)"
		local prefix=${CUSTOM_GCC_64_BIN:-aarch64-linux-android-}
		local gcc_bin=""
		if ! gcc_bin=$(find_bin_dir "$GCC64_DIR" "${prefix}gcc"); then
			fetch_toolchain_generic "${CUSTOM_GCC_64_SOURCE}" "${CUSTOM_GCC_64_BRANCH:-}" "$GCC64_DIR"
			gcc_bin=$(find_bin_dir "$GCC64_DIR" "${prefix}gcc") \
				|| gcc_bin=$(find_bin_dir "$GCC64_DIR" "${prefix}ld") \
				|| die "could not find ${prefix}gcc or ${prefix}ld under ${GCC64_DIR}"
		else
			info "reusing cached custom GCC (arm64) at ${gcc_bin}"
		fi
		export_env GCC_64 "CROSS_COMPILE=${gcc_bin}/${prefix}"
		export_env GCC_64_PREFIX "${gcc_bin}/${prefix}"
		if is_true "${USE_GCC_COMPILER:-false}" && [ -x "${gcc_bin}/${prefix}gcc" ]; then
			local gver
			gver=$("${gcc_bin}/${prefix}gcc" --version | head -n1)
			ok "gcc compiler ready: ${gver}"
			summary "| Compiler | \`${gver}\` |"
		fi
		endgroup
	elif is_true "${ENABLE_GCC_ARM64:-false}"; then
		group "Setting up AOSP GCC (arm64)"
		local gcc_bin=""
		if ! gcc_bin=$(find_bin_dir "$GCC64_DIR" "aarch64-linux-android-ld"); then
			mkdir -p "$GCC64_DIR"
			fetch "https://android.googlesource.com/platform/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9/+archive/refs/tags/${gcc_tag}.tar.gz" \
				"${WORKSPACE}/gcc-aarch64.tar.gz"
			extract_archive "${WORKSPACE}/gcc-aarch64.tar.gz" "$GCC64_DIR"
			rm -f "${WORKSPACE}/gcc-aarch64.tar.gz"
			gcc_bin=$(find_bin_dir "$GCC64_DIR" "aarch64-linux-android-ld") \
				|| die "AOSP arm64 GCC extraction failed under ${GCC64_DIR}"
		else
			info "reusing cached AOSP GCC (arm64) at ${gcc_bin}"
		fi
		export_env GCC_64 "CROSS_COMPILE=${gcc_bin}/aarch64-linux-android-"
		export_env GCC_64_PREFIX "${gcc_bin}/aarch64-linux-android-"
		if is_true "${USE_GCC_COMPILER:-false}" && [ -x "${gcc_bin}/aarch64-linux-android-gcc" ]; then
			local gver
			gver=$("${gcc_bin}/aarch64-linux-android-gcc" --version | head -n1)
			ok "gcc compiler ready: ${gver}"
			summary "| Compiler | \`${gver}\` |"
		fi
		endgroup
	fi

	if is_true "${USE_CUSTOM_GCC_32:-false}"; then
		group "Setting up custom GCC (arm32)"
		local prefix=${CUSTOM_GCC_32_BIN:-arm-linux-androideabi-}
		local gcc_bin=""
		if ! gcc_bin=$(find_bin_dir "$GCC32_DIR" "${prefix}gcc"); then
			fetch_toolchain_generic "${CUSTOM_GCC_32_SOURCE}" "${CUSTOM_GCC_32_BRANCH:-}" "$GCC32_DIR"
			gcc_bin=$(find_bin_dir "$GCC32_DIR" "${prefix}gcc") \
				|| gcc_bin=$(find_bin_dir "$GCC32_DIR" "${prefix}ld") \
				|| die "could not find ${prefix}gcc or ${prefix}ld under ${GCC32_DIR}"
		else
			info "reusing cached custom GCC (arm32) at ${gcc_bin}"
		fi
		export_env GCC_32 "CROSS_COMPILE_ARM32=${gcc_bin}/${prefix}"
		endgroup
	elif is_true "${ENABLE_GCC_ARM32:-false}"; then
		group "Setting up AOSP GCC (arm32)"
		local gcc_bin=""
		if ! gcc_bin=$(find_bin_dir "$GCC32_DIR" "arm-linux-androideabi-ld"); then
			mkdir -p "$GCC32_DIR"
			fetch "https://android.googlesource.com/platform/prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9/+archive/refs/tags/${gcc_tag}.tar.gz" \
				"${WORKSPACE}/gcc-arm.tar.gz"
			extract_archive "${WORKSPACE}/gcc-arm.tar.gz" "$GCC32_DIR"
			rm -f "${WORKSPACE}/gcc-arm.tar.gz"
			gcc_bin=$(find_bin_dir "$GCC32_DIR" "arm-linux-androideabi-ld") \
				|| die "AOSP arm32 GCC extraction failed under ${GCC32_DIR}"
		else
			info "reusing cached AOSP GCC (arm32) at ${gcc_bin}"
		fi
		export_env GCC_32 "CROSS_COMPILE_ARM32=${gcc_bin}/arm-linux-androideabi-"
		endgroup
	fi
}

# boot image tools are only needed when repacking a boot image on a non-dry run.
setup_mkbootimg() {
	is_true "${BUILD_BOOT_IMG:-false}" || return 0
	is_true "${DRY_RUN:-false}" && return 0

	local dir="${WORKSPACE}/tools"
	mkdir -p "$dir"

	if [ "${BOOT_IMG_BACKEND:-auto}" = "magiskboot" ]; then
		group "Setting up magiskboot"
		if command -v magiskboot >/dev/null 2>&1; then
			ok "using system magiskboot: $(command -v magiskboot)"
		elif [ -x "${dir}/magiskboot" ]; then
			ok "reusing ${dir}/magiskboot"
		elif [ -n "${MAGISKBOOT_URL:-}" ]; then
			fetch "$MAGISKBOOT_URL" "${dir}/magiskboot"
			chmod +x "${dir}/magiskboot"
			ok "magiskboot downloaded"
		else
			die "BOOT_IMG_BACKEND=magiskboot requires magiskboot in PATH or MAGISKBOOT_URL"
		fi
		endgroup
		return 0
	fi

	group "Setting up mkbootimg tools"
	if [ -f "${dir}/mkbootimg.py" ] && [ -f "${dir}/unpack_bootimg.py" ]; then
		ok "reusing existing mkbootimg tools"
	else
		rm -rf "$dir"
		git_clone_ref "https://android.googlesource.com/platform/system/tools/mkbootimg" "main-kernel" "$dir"
		ok "mkbootimg ready"
	fi
	endgroup
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	setup_clang
	setup_gcc
	setup_mkbootimg
fi
