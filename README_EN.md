[中文](README.md) | **English**

# KernelSU Action

A GitHub Actions (and local / Docker) workflow that integrates KernelSU (and its forks), SUSFS, Baseband-guard, LXC & Docker container support, and common patches into an Android kernel, producing a flashable AnyKernel3 package.

Assumes some familiarity with Android kernels.

## Warning :warning:

If you are not the kernel author, please keep KernelSU builds made from someone else's work to yourself rather than redistributing them. It is a matter of respecting their effort.

## Supported kernels

| Kernel | Status |
| --- | --- |
| `3.18` `4.4` `4.9` `4.14` `4.19` `5.4` | Non-GKI, fully supported (`3.18`/`4.4` support both GCC `USE_GCC_COMPILER=true` and Clang `USE_GCC_COMPILER=false`) |
| `5.10` `5.15` `6.1` `6.6` `6.12` `6.18` | GKI source trees, built with `make` |

> This builds a **source-integrated (built-in)** kernel. If all you want is the GKI loadable module (`kernelsu.ko`), use upstream's DDK flow instead.

### Example profiles (`3.18` – `6.18`)

| Kernel | Profile | Toolchain | Setup |
| --- | --- | --- | --- |
| `3.18` | [`config/nongki-3.18.env`](config/nongki-3.18.env) | GCC 4.9 / Clang `r416183b` | `rsuntk` + `path_umount` |
| `4.4` | [`config/nongki-4.4.env`](config/nongki-4.4.env) | GCC 4.9 / Clang `r416183b` | `rsuntk` + `path_umount` |
| `4.9` | [`config/nongki-4.9.env`](config/nongki-4.9.env) | Clang `r450784e` | `sukisu-nova` (`builtin`) + SUSFS |
| `4.14` | [`config/nongki-4.14.env`](config/nongki-4.14.env) | Clang `r450784e` | `sukisu-nova` (`builtin`) + SUSFS |
| `4.19` | [`config/nongki-4.19-susfs.env`](config/nongki-4.19-susfs.env) | Clang `r450784e` | `sukisu-nova` (`builtin`) + SUSFS |
| `5.4` | [`config/nongki-5.4.env`](config/nongki-5.4.env) | Clang `r450784e` | `sukisu-nova` (`builtin`) + SUSFS |
| `5.10` | [`config/gki-android12-5.10.env`](config/gki-android12-5.10.env) | Clang `r510928` | `kernelsu-next` + SUSFS |
| `5.15` | [`config/gki-android13-5.15.env`](config/gki-android13-5.15.env) | Clang `r547379` | `sukisu-nova` + SUSFS + KPM |
| `6.1` | [`config/gki-android14-6.1.env`](config/gki-android14-6.1.env) | Clang `r547379` | `sukisu-nova` + SUSFS + KPM |
| `6.6` | [`config/gki-android15-6.6.env`](config/gki-android15-6.6.env) / [`gki-android15-6.6-lxc-docker.env`](config/gki-android15-6.6-lxc-docker.env) | Clang `r547379` | `sukisu-nova` + SUSFS + KPM (optional BBG / LXC / Docker) |
| `6.12` | [`config/gki-android16-6.12.env`](config/gki-android16-6.12.env) | Clang `r584948c` | `sukisu-nova` + SUSFS + KPM |
| `6.18` | [`config/gki-android17-6.18.env`](config/gki-android17-6.18.env) | Clang `r596125` | `sukisu-nova` + KPM |

## Quick start

1. Fork this repository.
2. Edit [`config.env`](config.env) — at minimum `KERNEL_SOURCE`, `KERNEL_SOURCE_BRANCH`, `KERNEL_CONFIG` and `KERNEL_IMAGE_NAME`.
3. Go to `Actions` → `Build Kernel` → `Run workflow`.
4. Pick your KernelSU variant, SUSFS, LXC & Docker, and other options, then run.
   - Want to test patches and `.config` without a 40-minute compile? Set `dry_run` to `true`.
5. Download the AnyKernel3 artifact (and `SHA256SUMS` / `build-manifest.json` in `meta-*`) and flash it from a custom recovery.

The dropdowns all default to `config`, meaning "use whatever the config file says". They **override** the matching key in `config.env` only when you actively change them.

To keep one profile per device, copy `config.env` to `config/<device>.env` and pass that path as `Config file to build`. See [`examples/matrix-build.yml`](examples/matrix-build.yml) for parallel multi-device / multi-variant builds.

## Supported KernelSU variants

Selected with `KSU_VARIANT`:

| Value | Project | Notes |
| --- | --- | --- |
| `none` | — | No root solution, plain kernel build (can still use `ENABLE_LXC` / `ENABLE_DOCKER`, etc.) |
| `kernelsu` | [tiann/KernelSU](https://github.com/tiann/KernelSU) | The original. **Dropped non-GKI support at v1.0**, so older kernels are pinned to `v0.9.5` automatically |
| `kernelsu-next` | [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next) | Branches are `dev` (default), `stable`, `legacy`. Use `legacy` for older kernels |
| `sukisu-nova` | [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova) | Formerly SukiSU-Ultra. `main` is the modular v4 tree (supports KPM); `builtin` and `builtin-new` are source-integrated trees that ship SUSFS (`sukisu-ultra` still works as an alias) |
| `resukisu` | [ReSukiSU](https://github.com/ReSukiSU/ReSukiSU) | A re-fork of SukiSU-Nova aimed at legacy/non-GKI kernels, with multi-manager support |
| `rsuntk` | [rsuntk/KernelSU](https://github.com/rsuntk/KernelSU) | Also known as RKSU |
| `custom` | Any fork | Uses `KSU_CUSTOM_REPO`, `KSU_CUSTOM_SETUP_REF`, `KSU_CUSTOM_DIR` (including community mirrors) |

`KSU_REF` takes a branch, tag or commit SHA. **Leave it blank** to let the action pick a sensible ref for your kernel version. Refs are validated before invoking `setup.sh`, and the downloaded script's SHA-256 is logged.

## SUSFS

Set `ENABLE_SUSFS=true`. Patches come from [susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu); the branch is chosen from your kernel version (`SUSFS_BRANCH=auto`) or can be overridden manually. Set `SUSFS_DISABLE_LOG=true` to disable kernel logging.

Boolean/tristate `KSU_SUSFS*` Kconfig options are discovered dynamically from the patched tree (string/int/hex options are skipped automatically).

- KernelSU-Next `legacy` and pinned revisions with the same layout use the local SUSFS v1.5.5 port. The script checks the version before copying files and preserves KernelSU-Next's Manager signature policy. Variants with built-in SUSFS, such as SukiSU-Nova `builtin`, skip the KernelSU-side patch.
- For 4.19 kernels using SUSFS v1.5.5 from `kernel-4.19`, the script tries the sm8250 patch first. It falls back to the upstream patch only on a dry-run mismatch. A write error stops the build and may leave partial changes. Restart with a clean source tree.

## LXC & Docker support (independently selectable)

`ENABLE_LXC` and `ENABLE_DOCKER` are **two independent switches** — enable either one on its own, or both together (matching the `lxc` and `docker` workflow inputs):

- **Shared container baseline** (applied when either is enabled):
  - Disables `CONFIG_ANDROID_PARANOID_NETWORK`;
  - Enables Namespaces (`UTS/IPC/USER/PID/NET`), core Cgroups (`CPUACCT/DEVICE/FREEZER/SCHED/PIDS/CPUSETS/MEMCG/BLK_CGROUP`), SysV IPC, POSIX Mqueue, Seccomp, and base Bridge/Veth/NAT networking;
  - Intentionally leaves `CONFIG_RT_GROUP_SCHED` untouched so Android `schedtune` scheduling remains intact;
  - Applies the `cgroup.c` compatibility patch (`ENABLE_CONTAINER_CGROUP_PATCH=true`): patches `cgroup_add_file()` to create subsystem-prefixed symlinks via `kernfs_create_link()` when mounted with `CGRP_ROOT_NOPREFIX`.
- **LXC-specific (`ENABLE_LXC=true`)**: `CONFIG_UNIX98_PTYS`, `CONFIG_CHECKPOINT_RESTORE`, `CONFIG_FUSE_FS`, `CONFIG_NET_CLS_CGROUP`, `CONFIG_CGROUP_NET_PRIO`/`CLASSID`.
- **Docker-specific (`ENABLE_DOCKER=true`)**: `CONFIG_OVERLAY_FS` (`REDIRECT_DIR`/`INDEX`), `CONFIG_BLK_DEV_DM`, `CONFIG_DM_THIN_PROVISIONING`, `CONFIG_BRIDGE_NETFILTER`, `CONFIG_IPVLAN`, `CONFIG_VXLAN`, IPVS / Netfilter (`ADDRTYPE`, `CONNTRACK`, `MASQUERADE`, `NF_TABLES`), `CONFIG_CGROUP_BPF`.
- **Effective `.config` assertion**: verifies right after `make defconfig` that the required symbols for whichever option(s) you enabled survived dependency resolution.
- See [`config/gki-android15-6.6-lxc-docker.env`](config/gki-android15-6.6-lxc-docker.env) for a sample profile.

## Security & extra patches

| Option | Effect |
| --- | --- |
| `ENABLE_BBG` | Integrates [Baseband-guard](https://github.com/vc-teahouse/Baseband-guard) LSM (`CONFIG_BBG=y` and registers `baseband_guard` in `CONFIG_LSM` defaults) |
| `ENABLE_PATH_UMOUNT` | Backports `path_umount()` (plus `fs/internal.h` prototype) for kernels older than 5.9 |
| `ENABLE_HIDE_STUFF` | Extra removal of KernelSU traces |
| `ENABLE_KPM` | SukiSU-Nova's Kernel Patch Module support (`sukisu-nova` + `arm64` only) |
| `KSU_HOOK_MODE` | `auto` (kprobes on 5.10+, manual below) / `kprobes` / `manual` / `tracepoint` / `syscall` / `none` |
| `ENABLE_BBR` / `ENABLE_ZRAM_OPTIMIZE` | Enable TCP BBR congestion control / LZ4 ZRAM presets |
| `CUSTOM_PATCH_DIR` / `CUSTOM_PATCH_URLS` | Apply local (`pre/` and root/`post/`) or remote `.patch` files cleanly |

## Caching, LTO, Dry-Run & Diagnostics

- **Toolchain & ccache**: `ENABLE_TOOLCHAIN_CACHE=true` caches downloaded Clang/GCC toolchains via `actions/cache`; `ENABLE_CCACHE=true` persists ccache in a consistent `CCACHE_DIR` and prints `ccache -s` stats.
- **Granular LTO**: `LTO_MODE` accepts `default`, `thin`, `full`, or `none` (backward-compatible with `DISABLE_LTO=true`).
- **Effective `.config` assertions**: catches dropped `CONFIG_KSU`, `CONFIG_KSU_SUSFS`, `CONFIG_KPM`, `CONFIG_BBG`, and LXC/Docker options right after `make defconfig`.
- **Dry-run preflight**: `DRY_RUN=true` runs config, clone, KSU, patches, `make defconfig`, and `.config` verification without compiling.
- **Failure diagnostics**: failed CI runs automatically upload `diagnostics-*` (`defconfig.diff`, `effective.config`, and any `*.rej` reject files).

## Toolchains

Verified working AOSP Clang pairs (2026-07):

| `CLANG_BRANCH` | `CLANG_VERSION` |
| --- | --- |
| `main-kernel` | `r596125` (newest) |
| `main-kernel-2026` | `r584948c` |
| `main-kernel-2025` | `r547379` |
| `main-kernel-build-2024` | `r510928` |
| `master-kernel-build-2022` | `r450784e` |
| `master-kernel-build-2021` | `r416183b` |

Use `r416183b` (Clang) or GCC for `3.18`–`4.4`, `r450784e` for `4.9`–`4.19`, and `r547379` or newer for `5.10+`. Custom toolchains (`USE_CUSTOM_CLANG=true`) automatically detect nested `*/bin/clang` directories inside archives.

## Packaging & Notifications

- **AnyKernel3 (`AK3_MODE=auto|gki|legacy`)**: removes upstream sample scripts and generates a clean `anykernel.sh` with `IS_SLOT_DEVICE=auto` and `split_boot/flash_boot` (GKI 5.10+) or `dump_boot/write_boot` (legacy).
- **`boot.img` repacking (`BOOT_IMG_BACKEND=auto|mkbootimg|magiskboot`)**: accepts URLs or local files; uses `shlex.split` for `mkbootimg` (preserving spaces inside `--cmdline`) or `magiskboot`.
- **Releases & provenance**: includes `SHA256SUMS`, `build-manifest.json`, `defconfig.diff`, and the variant's Manager APK link.
- **Telegram / Discord**: configure repository secrets `TG_BOT_TOKEN` + `TG_CHAT_ID` (optional `TG_THREAD_ID`) or `DISCORD_WEBHOOK_URL` to receive build notifications (Telegram attaches the AnyKernel3 zip automatically when <= 50 MiB).

## Local & Docker builds

```bash
# Run locally (Linux / WSL)
bash scripts/run-local.sh config.env
bash scripts/run-local.sh config/gki-android15-6.6-lxc-docker.env --dry-run

# Or build in the exact Ubuntu 24.04 environment via Docker
docker build -t kernelsu-action .
docker run --rm -v "$PWD:/work" kernelsu-action config/gki-android15-6.6.env
```

## Layout

```
.github/workflows/
  build-kernel.yml   build entry point (workflow_dispatch + workflow_call)
  ci.yml             shellcheck / actionlint / unit tests / config validation / upstream link check
examples/
  matrix-build.yml   parallel multi-device / multi-variant matrix example
scripts/
  lib.sh             logging, retry, portable sed, git SHA clone, Kconfig helpers
  config.sh          config resolution, input overrides, validation
  toolchain.sh       clang / gcc / mkbootimg / magiskboot
  source.sh          kernel source checkout
  kernelsu.sh        variant registry (including custom) and installation
  patches.sh         SUSFS / path_umount / hide_stuff / hooks / BBG / LXC&Docker / custom patches / KPM
  build.sh           defconfig injection, .config verification, compilation
  package.sh         AnyKernel3 / boot.img / build-manifest.json / SHA256SUMS
  notify.sh          Telegram / Discord notifications
  run-local.sh       local & Docker single-command runner
patches/
  legacy_ksu_hooks.sh  sed-based hook script (fallback for manual mode)
tests/
  run_tests.sh       automated unit test suite
Dockerfile           Ubuntu 24.04 local build image
```

## Credits

- [AnyKernel3](https://github.com/osm0sis/AnyKernel3)
- [AOSP](https://android.googlesource.com)
- [KernelSU](https://github.com/tiann/KernelSU)
- [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next)
- [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova)
- [ReSukiSU](https://github.com/ReSukiSU/ReSukiSU)
- [susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu)
- [Baseband-guard](https://github.com/vc-teahouse/Baseband-guard)
- [SukiSU_patch](https://github.com/SukiSU-Nova/SukiSU_patch)
- [xiaoxindada](https://github.com/xiaoxindada)
