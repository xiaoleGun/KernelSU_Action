#!/usr/bin/env bash
# Shared helpers for the KernelSU Action build scripts.
# Sourced by every scripts/*.sh; never executed directly.

set -euo pipefail

# These scripts use associative arrays and ${!var} indirection, so bash 4+ is
# required. GitHub's Ubuntu runners ship bash 5; macOS still ships 3.2, which
# fails with a baffling "unbound variable" inside an array literal instead of
# anything that points at the real cause.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
	printf '[x] bash 4 or newer is required (found %s at %s).\n' \
		"${BASH_VERSION:-unknown}" "${BASH:-bash}" >&2
	printf '    On macOS: brew install bash, then run with /opt/homebrew/bin/bash\n' >&2
	exit 1
fi

# ---------------------------------------------------------------- logging ---

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
	_C_RED=$'\033[31m'; _C_GRN=$'\033[32m'; _C_YEL=$'\033[33m'
	_C_BLU=$'\033[34m'; _C_DIM=$'\033[2m'; _C_RST=$'\033[0m'
else
	_C_RED=''; _C_GRN=''; _C_YEL=''; _C_BLU=''; _C_DIM=''; _C_RST=''
fi

info() { printf '%s[*]%s %s\n' "$_C_BLU" "$_C_RST" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$_C_GRN" "$_C_RST" "$*"; }
warn() {
	printf '%s[!]%s %s\n' "$_C_YEL" "$_C_RST" "$*" >&2
	[ -n "${GITHUB_ACTIONS:-}" ] && printf '::warning::%s\n' "$*" || true
}
debug() { [ -n "${RUNNER_DEBUG:-}" ] && printf '%s[d] %s%s\n' "$_C_DIM" "$*" "$_C_RST" >&2 || true; }

die() {
	printf '%s[x]%s %s\n' "$_C_RED" "$_C_RST" "$*" >&2
	[ -n "${GITHUB_ACTIONS:-}" ] && printf '::error::%s\n' "$*" || true
	exit 1
}

# group <title> -- collapsible section in the Actions log
group() {
	if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::group::%s\n' "$*"; else info "$*"; fi
}
endgroup() {
	if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::endgroup::\n'; fi
}

# --------------------------------------------------------- portability/sys ---

# sed_i <sed args...> -- portable in-place sed across GNU and BSD/macOS sed.
sed_i() {
	if sed --version >/dev/null 2>&1; then
		sed -i "$@"
	else
		sed -i '' "$@"
	fi
}

# sha256_file FILE -- print lowercase hex SHA-256 digest of FILE.
sha256_file() {
	local file=$1
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" | awk '{print $1}'
	else
		python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$file"
	fi
}

# cpu_count -- available logical CPU cores across Linux and macOS.
cpu_count() {
	nproc --all 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4
}

# ------------------------------------------------- GitHub Actions plumbing ---

# export_env KEY VALUE -- set for this shell *and* persist to later steps.
export_env() {
	local key=$1 val=${2-}
	export "$key=$val"
	if [ -n "${GITHUB_ENV:-}" ] && [ -w "${GITHUB_ENV}" ]; then
		# Heredoc form so values containing newlines or '=' survive intact.
		{
			printf '%s<<__GHEOF_%s__\n' "$key" "$key"
			printf '%s\n' "$val"
			printf '__GHEOF_%s__\n' "$key"
		} >>"$GITHUB_ENV"
	elif [ -n "${LOCAL_ENV_FILE:-}" ]; then
		mkdir -p "$(dirname "$LOCAL_ENV_FILE")"
		printf 'export %s=%q\n' "$key" "$val" >>"$LOCAL_ENV_FILE"
	fi
}

# summary <markdown...> -- append to the run's job summary (no-op locally).
summary() {
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -w "${GITHUB_STEP_SUMMARY}" ]; then
		printf '%s\n' "$*" >>"$GITHUB_STEP_SUMMARY"
	fi
}

# ------------------------------------------------------------ true / false ---

# is_true VALUE -- the repo's long-standing convention is "only 'true' means on",
# but accept the obvious synonyms so a stray "yes"/"1" is not silently ignored.
is_true() {
	case "$(printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
		true | yes | y | on | 1) return 0 ;;
		*) return 1 ;;
	esac
}

# ------------------------------------------------------------------ retry ---

# retry <attempts> <command...> -- exponential-ish backoff.
# Network flakiness against googlesource/github is common enough in CI that
# every download in this repo goes through here.
retry() {
	local attempts=$1; shift
	local n=1 delay=5
	until "$@"; do
		if [ "$n" -ge "$attempts" ]; then
			warn "command failed after ${attempts} attempts: $*"
			return 1
		fi
		warn "attempt ${n}/${attempts} failed, retrying in ${delay}s: $*"
		sleep "$delay"
		n=$((n + 1)); delay=$((delay * 2))
		[ "$delay" -gt 60 ] && delay=60
	done
	return 0
}

# ------------------------------------------------------------- downloading ---

# fetch URL DEST -- resumable, retrying download.
fetch() {
	local url=$1 dest=$2
	info "fetching ${url}"
	retry 4 curl -fsSL --connect-timeout 30 --retry 3 --retry-delay 3 -o "$dest" "$url" \
		|| die "failed to download ${url}"
	[ -s "$dest" ] || die "downloaded file is empty: ${url}"
}

# fetch_stdout URL -- print a URL's body, retrying. Used for small text files.
fetch_stdout() {
	retry 4 curl -fsSL --connect-timeout 30 "$1"
}

# extract_archive FILE DESTDIR -- handle .tar.gz/.tar.xz/.tar.zst/.zip uniformly.
extract_archive() {
	local file=$1 dest=$2
	mkdir -p "$dest"
	case "$file" in
		*.tar.gz | *.tgz)  tar -C "$dest" -xzf "$file" ;;
		*.tar.xz)          tar -C "$dest" -xJf "$file" ;;
		*.tar.zst)         tar -C "$dest" --zstd -xf "$file" ;;
		*.tar.bz2)         tar -C "$dest" -xjf "$file" ;;
		*.tar)             tar -C "$dest" -xf  "$file" ;;
		*.zip)             unzip -qo "$file" -d "$dest" ;;
		*) die "don't know how to extract ${file}" ;;
	esac
}

# ---------------------------------------------------------------- git refs ---

# is_commit_sha REF -- true when REF looks like a 7-40 char hex commit SHA.
is_commit_sha() {
	printf '%s' "${1-}" | grep -qE '^[0-9a-fA-F]{7,40}$'
}

# ref_exists REPO_URL REF -- does this branch, tag or commit SHA look valid?
#
# This guard is the single most important correctness check in the whole repo.
# Every KernelSU variant's setup.sh ends its checkout with
#     git checkout "$1" || echo "[-] Checkout default branch"
# so passing a ref that does NOT exist does not fail -- it silently leaves you
# on the default branch. Builds then "succeed" while quietly missing SUSFS or
# whichever feature the ref was supposed to bring in. Always validate first.
ref_exists() {
	local repo=$1 ref=$2
	[ -n "$ref" ] || return 1
	if git ls-remote --exit-code --heads --tags "$repo" "$ref" >/dev/null 2>&1; then
		return 0
	fi
	# Fall back to a raw commit-SHA check, which ls-remote cannot resolve.
	if is_commit_sha "$ref"; then
		return 0
	fi
	return 1
}

# git_clone_ref REPO REF DEST [RECURSIVE] -- shallow-clone a branch, tag or SHA.
# `git clone -b <sha>` fails in Git; SHAs require init + fetch --depth=1 + checkout.
git_clone_ref() {
	local repo=$1 ref=${2-} dest=$3 recursive=${4:-false}
	rm -rf "$dest"
	if [ -n "$ref" ] && is_commit_sha "$ref" && \
	   ! git ls-remote --exit-code --heads --tags "$repo" "$ref" >/dev/null 2>&1; then
		mkdir -p "$dest"
		git -C "$dest" init -q
		git -C "$dest" remote add origin "$repo"
		retry 3 git -C "$dest" fetch -q --depth=1 origin "$ref" \
			|| die "failed to fetch commit ${ref} from ${repo}"
		git -C "$dest" checkout -q FETCH_HEAD
		if is_true "$recursive"; then
			retry 3 git -C "$dest" submodule update --init --recursive --depth=1 -q \
				|| die "failed to initialize submodules in ${dest}"
		fi
	else
		local -a flags=(-q --depth=1)
		is_true "$recursive" && flags+=(--recursive)
		[ -n "$ref" ] && flags+=(-b "$ref")
		retry 3 git clone "${flags[@]}" "$repo" "$dest" \
			|| die "failed to clone ${repo}${ref:+ @ ${ref}}"
	fi
}

# ------------------------------------------------------------- Kconfig I/O ---
#
# The original workflow manipulated defconfigs with a pile of one-off `sed`
# expressions, which double-set options and cannot represent "turn this off".
# These helpers are idempotent: setting an option twice leaves one line.

# kconf_set FILE KEY VALUE   (KEY without the CONFIG_ prefix is auto-prefixed)
kconf_set() {
	local file=$1 key=$2 val=$3
	case "$key" in CONFIG_*) ;; *) key="CONFIG_${key}" ;; esac
	[ -f "$file" ] || die "defconfig not found: ${file}"
	# Drop any existing definition, in either the "=" or the "is not set" form.
	sed_i -E "\%^[[:space:]]*(# )?${key}[[:space:]]*(=| is not set)%d" "$file"
	if [ "$val" = "n" ]; then
		printf '# %s is not set\n' "$key" >>"$file"
	else
		printf '%s=%s\n' "$key" "$val" >>"$file"
	fi
	debug "kconfig: ${key}=${val}"
}

kconf_enable()  { kconf_set "$1" "$2" y; }
kconf_disable() { kconf_set "$1" "$2" n; }

# kconf_get FILE KEY -- echo the current value, empty if unset.
kconf_get() {
	local file=$1 key=$2
	case "$key" in CONFIG_*) ;; *) key="CONFIG_${key}" ;; esac
	[ -f "$file" ] || return 0
	sed -nE "s%^[[:space:]]*${key}=(.*)$%\1%p" "$file" | tail -n1
}

# kconf_value FILE KEY -- alias for kconf_get (returns 'n' when explicitly unset).
kconf_value() {
	local file=$1 key=$2 val
	case "$key" in CONFIG_*) ;; *) key="CONFIG_${key}" ;; esac
	[ -f "$file" ] || return 0
	val=$(kconf_get "$file" "$key")
	if [ -n "$val" ]; then
		printf '%s' "$val"
	elif grep -qE "^[[:space:]]*# ${key} is not set$" "$file"; then
		printf 'n'
	fi
}

# kconf_is_enabled FILE KEY -- true iff CONFIG_KEY=y in FILE.
kconf_is_enabled() {
	[ "$(kconf_get "$1" "$2")" = "y" ]
}

# kconf_set_many FILE KEY=VAL... -- convenience for long option blocks.
kconf_set_many() {
	local file=$1; shift
	local kv
	for kv in "$@"; do
		[ -n "$kv" ] || continue
		kconf_set "$file" "${kv%%=*}" "${kv#*=}"
	done
}

# --------------------------------------------------------------- patching ---

# apply_patch FILE [STRIP] -- apply a patch, tolerating already-applied state.
# Only a dry-run mismatch (1) is safe to retry with a different patch.
# Return 2 on operational errors, including partial writes. Callers often use
# if/||, which disables errexit throughout this function.
apply_patch() {
	local patch=$1 strip=${2:-1} fuzz
	[ -f "$patch" ] && [ -r "$patch" ] || { warn "cannot read patch: $patch"; return 2; }

	for fuzz in 2 3; do
		if patch -p"$strip" --force --fuzz="$fuzz" --dry-run --silent <"$patch" >/dev/null 2>&1; then
			patch -p"$strip" --force --fuzz="$fuzz" --no-backup-if-mismatch <"$patch" >/dev/null || {
				warn "failed writing $patch; the source tree may be partially patched"
				return 2
			}
			if [ "$fuzz" -eq 3 ]; then
				warn "$(basename "$patch") applied with fuzz; verify the result"
			else
				ok "applied $(basename "$patch")"
			fi
			return 0
		elif [ "$?" -ne 1 ]; then
			warn "dry run failed for $patch"
			return 2
		fi

		if patch -p"$strip" -R --force --fuzz="$fuzz" --dry-run --silent <"$patch" >/dev/null 2>&1; then
			warn "$(basename "$patch") is already applied, skipping"
			return 0
		elif [ "$?" -ne 1 ]; then
			warn "reverse dry run failed for $patch"
			return 2
		fi
	done
	warn "failed to apply $(basename "$patch")"
	return 1
}

# --------------------------------------------------------------- versions ---

# ver_ge A B -- version compare, true when A >= B. Used for kernel gating.
ver_ge() {
	[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

# kernel_version DIR -- read "MAJOR.PATCHLEVEL" out of a kernel tree Makefile.
kernel_version() {
	local dir=${1:-.} v p
	v=$(sed -nE 's/^VERSION[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "${dir}/Makefile" | head -n1)
	p=$(sed -nE 's/^PATCHLEVEL[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "${dir}/Makefile" | head -n1)
	[ -n "$v" ] && [ -n "$p" ] || return 1
	printf '%s.%s' "$v" "$p"
}
