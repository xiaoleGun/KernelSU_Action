**中文** | [English](README_EN.md)

# KernelSU Action

用 GitHub Actions（或本地 / Docker）为 Android 内核集成 KernelSU（及其各种分支）、SUSFS、Baseband-guard、LXC & Docker 容器支持与常用补丁，并产出可刷入的 AnyKernel3 包。

需要一定的内核与 Android 基础知识。

## 警告 :warning:

如果你不是内核作者，使用他人的劳动成果构建 KernelSU，请仅供自己使用，不要分享给别人，这是对原作者劳动成果的尊重。

## 支持范围

| 内核版本 | 状态 |
| --- | --- |
| `3.18` `4.4` `4.9` `4.14` `4.19` `5.4` | Non-GKI，完整支持（`3.18`/`4.4` 同时支持 GCC `USE_GCC_COMPILER=true` 与 Clang `USE_GCC_COMPILER=false`） |
| `5.10` `5.15` `6.1` `6.6` `6.12` `6.18` | GKI 源码树，使用 `make` 构建 |

> 本仓库构建的是 **源码内置（built-in）** 内核。若你只想要 GKI 的 LKM 模块（`kernelsu.ko`），请直接用上游的 DDK 方案。

### 示例配置一览（`3.18` – `6.18`）

| 内核 | 示例文件 | 默认工具链 | 默认方案 |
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
| `6.6` | [`config/gki-android15-6.6.env`](config/gki-android15-6.6.env) / [`gki-android15-6.6-lxc-docker.env`](config/gki-android15-6.6-lxc-docker.env) | Clang `r547379` | `sukisu-nova` + SUSFS + KPM（可选 BBG / LXC / Docker） |
| `6.12` | [`config/gki-android16-6.12.env`](config/gki-android16-6.12.env) | Clang `r584948c` | `sukisu-nova` + SUSFS + KPM |
| `6.18` | [`config/gki-android17-6.18.env`](config/gki-android17-6.18.env) | Clang `r596125` | `sukisu-nova` + KPM |

## 快速开始

1. Fork 本仓库。
2. 编辑 [`config.env`](config.env)，至少填好 `KERNEL_SOURCE`、`KERNEL_SOURCE_BRANCH`、`KERNEL_CONFIG`、`KERNEL_IMAGE_NAME`。
3. 打开 `Actions` → `Build Kernel` → `Run workflow`。
4. 在弹出的表单里选择 KernelSU 分支、是否启用 SUSFS、是否启用 LXC & Docker 等，然后运行。
   - 不确定配置能否过补丁？可先把 `dry_run` 设为 `true`，几分钟内即可验证补丁应用和生效的 `.config` 而无需完整编译。
5. 构建完成后在 Artifacts 下载 AnyKernel3 压缩包（及 `meta-*` 里的 `SHA256SUMS`、`build-manifest.json`），在 Recovery 中刷入。

表单里的下拉框默认都是 `config`，意思是"用配置文件里写的值"。只有你主动改成别的值时，它才会**覆盖** `config.env` 中的同名配置——所以日常调参不需要提交任何改动。

想给多台设备各留一份配置，就把 `config.env` 复制成 `config/<设备名>.env`，运行时在 `Config file to build` 里填该路径。也可参考 [`examples/matrix-build.yml`](examples/matrix-build.yml) 并行构建多设备/多分支。

## 支持的 KernelSU 分支

用 `KSU_VARIANT` 选择：

| 取值 | 项目 | 说明 |
| --- | --- | --- |
| `none` | — | 不集成 root，纯编译内核（可单独搭配 `ENABLE_LXC` / `ENABLE_DOCKER` 等特性） |
| `kernelsu` | [tiann/KernelSU](https://github.com/tiann/KernelSU) | 官方原版。**v1.0 起不再支持 Non-GKI**，旧内核会自动锁定到 `v0.9.5` |
| `kernelsu-next` | [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next) | 分支为 `dev`（默认）/ `stable` / `legacy`；旧内核请用 `legacy` |
| `sukisu-nova` | [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova) | 原 SukiSU-Ultra。`main` 为 v4 模块化树（支持 KPM）；`builtin` / `builtin-new` 为源码内置树且自带 SUSFS（旧名 `sukisu-ultra` 仍自动兼容） |
| `resukisu` | [ReSukiSU](https://github.com/ReSukiSU/ReSukiSU) | SukiSU-Nova 的再分支，主打旧内核/Non-GKI 兼容与多管理器支持 |
| `rsuntk` | [rsuntk/KernelSU](https://github.com/rsuntk/KernelSU) | 即 RKSU |
| `custom` | 自定义仓库 | 通过 `KSU_CUSTOM_REPO`、`KSU_CUSTOM_SETUP_REF`、`KSU_CUSTOM_DIR` 接入任意 fork 或社区镜像 |

`KSU_REF` 填分支名、tag 或 commit SHA。**留空**则按你的内核版本自动挑一个合适的引用。脚本会在调用上游 `setup.sh` 之前校验引用存在性，并记录脚本 SHA-256。

## SUSFS

`ENABLE_SUSFS=true` 即可。补丁来自 [susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu)，分支按内核版本自动选择：

| 内核 | SUSFS 分支 |
| --- | --- |
| 4.9 / 4.14 / 4.19 / 5.4 | `kernel-<版本>` |
| 5.10 | `gki-android12-5.10` |
| 5.15 | `gki-android13-5.15` |
| 6.1 | `gki-android14-6.1` |
| 6.6 | `gki-android15-6.6` |
| 6.12 | `gki-android16-6.12` |

自动映射不对时用 `SUSFS_BRANCH` 手动指定。可用 `SUSFS_DISABLE_LOG=true` 关闭内核日志输出。脚本会自动扫描打入的 Kconfig 中所有布尔/三态 `KSU_SUSFS*` 选项（自动跳过字符串/整型配置，防止误写 `=y`）。

- KernelSU-Next 的 `legacy` 分支和采用相同目录结构的固定版本使用仓库内的 SUSFS v1.5.5 适配补丁。脚本会在复制文件前检查版本，并保留 KernelSU-Next 自身的 Manager 签名规则。自带 SUSFS 的分支（如 SukiSU-Nova 的 `builtin`）会跳过 KernelSU 侧补丁。
- 4.19 内核使用 `kernel-4.19` 的 SUSFS v1.5.5 时，优先尝试 sm8250 补丁。只有预检不匹配才回退上游补丁。写入失败会终止构建，源码可能已被部分修改，请从干净的源码重新构建。

## LXC 与 Docker 容器支持（独立可选）

`ENABLE_LXC` 与 `ENABLE_DOCKER` 是**两个完全独立的开关**，可以单独开启其中一个，也可以同时开启（对应表单中的 `lxc` 和 `docker`）：

- **共有基础能力**（开启任一项即启用）：
  - 关闭 `CONFIG_ANDROID_PARANOID_NETWORK`（解除容器网络/socket 权限限制）；
  - 开启 Namespaces（`UTS/IPC/USER/PID/NET`）、基础 Cgroups（`CPUACCT/DEVICE/FREEZER/SCHED/PIDS/CPUSETS/MEMCG/BLK_CGROUP`）、SysV IPC、POSIX Mqueue、Seccomp、Bridge/Veth/NAT 基础网络；
  - 刻意不强制改动 `CONFIG_RT_GROUP_SCHED`，避免破坏 Android `schedtune` 调度；
  - 默认自动修补 `cgroup.c`（`ENABLE_CONTAINER_CGROUP_PATCH=true`）：为 `cgroup_add_file()` 注入 `CGRP_ROOT_NOPREFIX` + `kernfs_create_link()` 兼容逻辑，解决 Android 内核下 cgroup 子系统无前缀导致的挂载报错。
- **仅 `ENABLE_LXC=true` 追加**：`CONFIG_UNIX98_PTYS`、`CONFIG_CHECKPOINT_RESTORE`、`CONFIG_FUSE_FS`、`CONFIG_NET_CLS_CGROUP`、`CONFIG_CGROUP_NET_PRIO`/`CLASSID` 等。
- **仅 `ENABLE_DOCKER=true` 追加**：`CONFIG_OVERLAY_FS`（含 `REDIRECT_DIR`/`INDEX`）、`CONFIG_BLK_DEV_DM`、`CONFIG_DM_THIN_PROVISIONING`、`CONFIG_BRIDGE_NETFILTER`、`CONFIG_IPVLAN`、`CONFIG_VXLAN`、IPVS / Netfilter `ADDRTYPE`/`CONNTRACK`/`MASQUERADE`/`NF_TABLES`、`CONFIG_CGROUP_BPF` 等。
- **独立 `.config` 断言**：`make defconfig` 后按所选模式分别校验必需项是否真正在 `out/.config` 生效。
- 参考示例配置：[`config/gki-android15-6.6-lxc-docker.env`](config/gki-android15-6.6-lxc-docker.env)。

## 安全增强与其它补丁

| 选项 | 作用 |
| --- | --- |
| `ENABLE_BBG` | 集成 [Baseband-guard](https://github.com/vc-teahouse/Baseband-guard) LSM（`CONFIG_BBG=y` 并自动注册到 `CONFIG_LSM`），拦截对基带/关键分区的未授权写入 |
| `ENABLE_PATH_UMOUNT` | 为 5.9 以下内核从上游回移 `path_umount()`（含 `fs/internal.h` 原型声明） |
| `ENABLE_HIDE_STUFF` | 额外清除内核中的 KernelSU 痕迹 |
| `ENABLE_KPM` | SukiSU-Nova 的 Kernel Patch Module 支持，编译后对 Image 执行 `patch_linux`。仅 `sukisu-nova` + `arm64` |
| `KSU_HOOK_MODE` | hook 方式：`auto`（5.10+ 用 kprobes，更旧的用 manual）/ `kprobes` / `manual` / `tracepoint` / `syscall` / `none` |
| `ENABLE_BBR` / `ENABLE_ZRAM_OPTIMIZE` | 一键开启 TCP BBR 拥塞控制 / LZ4 ZRAM 优化 |
| `CUSTOM_PATCH_DIR` / `CUSTOM_PATCH_URLS` | 自定义补丁队列：支持 `pre/`（KernelSU/SUSFS 前）与根目录/`post/`（之后）按序打入本地或远程 `.patch` |

## 编译、缓存与预检

- **工具链缓存 & `ccache`**：开启 `ENABLE_TOOLCHAIN_CACHE=true`（默认）和 `ENABLE_CCACHE=true`（默认）后，GitHub Actions 会分别缓存 Clang/GCC 工具链与统一路径的 `ccache`，并打印命中率统计。
- **细粒度 LTO**：`LTO_MODE` 支持 `default` / `thin` / `full` / `none`（兼容旧的 `DISABLE_LTO=true`）。
- **`.config` 生效断言**：在全量编译前校验 `CONFIG_KSU`、`CONFIG_KSU_SUSFS`、`CONFIG_KPM`、`CONFIG_BBG`、LXC/Docker 等关键开关已在 `out/.config` 中生效。
- **Dry-Run 预检**：设置 `DRY_RUN=true` 仅执行配置解析 → 拉源码 → 打补丁 → `make defconfig` → `.config` 断言，不进入编译。
- **失败诊断包**：CI 失败时自动上传 `diagnostics-*` artifact（含 `defconfig.diff`、`effective.config` 与所有 `*.rej` 冲突文件）。

## 工具链

已验证可用的 AOSP Clang 组合（2026-07）：

| `CLANG_BRANCH` | `CLANG_VERSION` |
| --- | --- |
| `main-kernel` | `r596125`（最新） |
| `main-kernel-2026` | `r584948c` |
| `main-kernel-2025` | `r547379` |
| `main-kernel-build-2024` | `r510928` |
| `master-kernel-build-2022` | `r450784e` |
| `master-kernel-build-2021` | `r416183b` |

`3.18`–`4.4` 支持 GCC 或 Clang `r416183b`，`4.9`–`4.19` 建议用 `r450784e`，`5.10+` 用 `r547379` 或更新。第三方 Clang（`USE_CUSTOM_CLANG=true`）即使压缩包多了一层顶层目录也能自动探测 `*/bin/clang`。

## 打包与消息通知

- **AnyKernel3（`AK3_MODE=auto|gki|legacy`）**：自动清除上游示例脚本，按内核版本（5.10+ 用 `split_boot/flash_boot`，旧内核用 `dump_boot/write_boot`）生成干净的 `anykernel.sh`，正确设置 `IS_SLOT_DEVICE=auto`。
- **`boot.img` 重打包（`BOOT_IMG_BACKEND=auto|mkbootimg|magiskboot`）**：支持直链或本地文件；支持 AOSP `mkbootimg`（安全解析含空格的 `--cmdline`）与 `magiskboot`。
- **Release 与校验**：产物附带 `SHA256SUMS`、`build-manifest.json`、`defconfig.diff` 与对应管理器下载链接。
- **Telegram / Discord 推送**：在仓库 Secrets 中配置 `TG_BOT_TOKEN` + `TG_CHAT_ID`（可选 `TG_THREAD_ID`）或 `DISCORD_WEBHOOK_URL` 后，构建成功会自动推送摘要（Telegram 50 MiB 以内直接附带 AnyKernel3 zip）。

## 本地与 Docker 运行

```bash
# 本地运行（Linux / WSL，macOS 需 bash 4+ 仅可用于 dry-run / 脚本调试）
bash scripts/run-local.sh config.env
bash scripts/run-local.sh config/gki-android15-6.6-lxc-docker.env --dry-run

# 使用 Docker 在本地复现与 CI 完全一致的 Ubuntu 24.04 编译环境
docker build -t kernelsu-action .
docker run --rm -v "$PWD:/work" kernelsu-action config/gki-android15-6.6.env
```

## 仓库结构

```
.github/workflows/
  build-kernel.yml   构建入口（workflow_dispatch + workflow_call）
  ci.yml             shellcheck / actionlint / 单元测试 / 配置校验 / 上游链接巡检
examples/
  matrix-build.yml   多设备/多分支并行矩阵构建示例
scripts/
  lib.sh             日志、重试、跨平台 sed、git SHA 克隆、Kconfig 读写等公共函数
  config.sh          配置解析、输入覆盖、校验
  toolchain.sh       clang / gcc / mkbootimg / magiskboot
  source.sh          拉取内核源码
  kernelsu.sh        KernelSU 分支注册表（含 custom）与安装
  patches.sh         SUSFS / path_umount / hide_stuff / hooks / BBG / LXC&Docker / 自定义补丁 / KPM
  build.sh           defconfig 注入、.config 生效断言与编译
  package.sh         AnyKernel3 / boot.img / build-manifest.json / SHA256SUMS
  notify.sh          Telegram / Discord 构建通知
  run-local.sh       本地 / Docker 一键串联执行入口
patches/
  legacy_ksu_hooks.sh  旧版 sed hook 脚本（manual 模式的兜底）
tests/
  run_tests.sh       自动化单元测试套件
Dockerfile           Ubuntu 24.04 本地编译镜像
```

## 感谢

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
