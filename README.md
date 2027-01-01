<div align="center">
<h1>OpenWrt — JDCloud 6.18 云编译</h1>

## 特别提示

- **本人不对任何人因使用本固件所遭受的任何理论或实际的损失承担责任！**

- **本固件禁止用于任何商业用途，请务必严格遵守国家互联网使用相关法律规定！**

## 项目说明
- 默认管理地址：**`10.0.0.1`**，默认用户：**`root`**，默认密码：**`none`**，默认主机名：**`HOMR`**
- 默认 WiFi 名称：**`Superman`**，默认 WiFi 密码：**`@1234567890`**，地区：**`US`**
- 默认主题：**`Vantage`**（`luci-theme-vantage` + `luci-app-vantage` 仪表盘）
- 内核：**6.18**（`CONFIG_TESTING_KERNEL=y`），内核不内建 BTF，改为注入外部 `vmlinux-btf`（6.18.68）供 honk eBPF 使用
- 透明代理：**`honk`**（`kenzok8/openwrt-honk@v2026.12.24.1`）+ `luci-app-honk` + `v2ray-geoip` / `v2ray-geosite`；另含 `OAF`、`gecoosac`、`harbor-file`、`podman UI` 等
- EasyMesh R2（仅 WiFi 版）：**`prplmesh` 6.2.0** + **`prplmesh-helper`**（`fxfall/zmesh-prplmesh@main`，随构建记录实际 commit 到 `third-party-sources.txt`）；无 LuCI，终端用 `prplmesh-ctl`，详见下文
- [云编译来源](https://github.com/haiibo/OpenWrt) [视频教程](https://www.youtube.com/watch?v=6j4ofS0GT38) [问题合集](https://github.com/LiBwrt/openwrt-6.x/issues)

## 固件编译
只保留 6.18 内核的 JDCloud 固件，其他分支与机型配置已移除：

| 工作流 | 配置文件 | 产物前缀 |
| --- | --- | --- |
| `JDCloud-6.18-ImmortalWrt` | `configs/JDCloud.config` | `Arthur.Athena` |
| `JDCloud-NoWiFi-6.18-ImmortalWrt` | `configs/JDCloud.NoWiFi.config` | `Arthur.Athena.Taiyi.NoWiFi` |

- 在 `Actions` 中运行对应 workflow 即可开始编译，也可运行 `Trigger-All-Workflows` 一次触发全部 6.18 工作流。
- `Generate-Config` 只生成并校验完整 `.config`（不编译固件），约 2 分钟产出，可用于快速核对配置项。
- 修改 `configs/General.config` 或设备配置增删插件；不需要的软件包请改为 `n`，仅在前面加 `#` 无效。
- 修改默认 IP、主机名、WiFi 等在 `scripts/Roc-script.sh` 中进行。
- 编译源为 `https://github.com/laipeng668/immortalwrt.git` 的 `openwrt-25.12` 分支，并通过 `CONFIG_TESTING_KERNEL=y` 选用 6.18 测试内核。
- 编译约需 1–2 小时，完成后在仓库 [Releases](https://github.com/yufanpin/openwrt-ci-roc/releases) 对应 Tag（`JDCloud-6.18`）下载固件与 `Arthur.Athena.config`。
- 每次固件构建都会记录第三方仓库的实际分支和 commit，并在 Release 中附带 `<固件前缀>.third-party-sources.txt` 供核对；该记录文件不会写入固件。

## honk 内核要求
- JDCloud 机型的内核分区上限为 `KERNEL_SIZE := 6144k`，内建 `CONFIG_KERNEL_DEBUG_INFO_BTF=y` 会把 `uImage.itb` 撑到约 7.6MB 导致打包失败，因此**不内建 BTF**（`# CONFIG_KERNEL_DEBUG_INFO_BTF is not set`）。
- `scripts/Roc-script.sh` 会下载 `kenzok8/vmlinux-btf` 的 `6.18.68 / aarch64_cortex-a53` 包（SHA-256 校验）并用 `scripts/adumpk.py` 提取 `vmlinux`，注入 rootfs 的 `/usr/lib/debug/boot/vmlinux` 并创建 `vmlinux-6.18.68` 软链；honk 的 `preflight` 与 cilium/ebpf 会自动回退读取。
- 数据面与依赖由 `honk` 的 DEPENDS 自动带入：`kmod-sched-core`（`NET_CLS_ACT`）、`kmod-sched-bpf`、`kmod-veth`、`kmod-nft-queue`（`NETFILTER_NETLINK_QUEUE`）、`ip-full`、`sqlite3-cli`、`coreutils-stat`、`usign`、`ca-bundle`、`jsonfilter`、`jshn`、`ubus` 以及 `v2ray-geoip/geosite`。
- 固件启动后可用以下命令确认 BTF 生效：
  - `ls -l /usr/lib/debug/boot/vmlinux`
  - `lsmod | grep -E "sch_ingress|cls_bpf|veth|nft_queue"`
  - `grep " /sys/fs/bpf " /proc/mounts`

## EasyMesh R2（prplMesh，仅 WiFi 版）

- 固件已内置 `prplmesh`（6.2.0，Controller + Agent）与 `prplmesh-helper`；`wpad-openssl` 完整版保证 Multi-AP 与 WPS 配对。`JDCloud.NoWiFi` 配置**不含**该功能。
- 主路由：`prplmesh-ctl controller <ssid> <key> [psk2|sae|sae-mixed]`（同时启用本机 Agent）。
- 副路由：重置/刷机后把任意有线口接入上游 EasyMesh 主路由 LAN 口，开机或热插拔检测到 IEEE 1905.1 帧即自动接管为有线 Agent；也可手动 `prplmesh-ctl adopt-wired`。
- 只想手动控制不被自动接管：`prplmesh-ctl auto-adopt disable`；恢复独立路由：`prplmesh-ctl standalone`。
- 状态与拓扑：`prplmesh-ctl status`、`prplmesh-ctl auto-adopt status`。
- 注意：`prplmesh` 走 hostapd/ubus 动态建 VAP，与 NSS Wi-Fi 卸载共存未经上游验证；接口名由 `prplmesh-ctl` 统一映射为 `wlanN`，请勿手工改无线 UCI。

## 页面预览
![Homepage](Homepage.png)
</div>
