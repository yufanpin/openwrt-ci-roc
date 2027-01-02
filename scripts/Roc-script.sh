#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DEVICE_CONFIG_FILE="${1:-${CONFIG_FILE:-}}"
GENERAL_CONFIG_FILE="${2:-${GENERAL_CONFIG_FILE:-configs/General.config}}"
GIT_CLONE_RETRY_COUNT="${GIT_CLONE_RETRY_COUNT:-3}"
THIRD_PARTY_SOURCES_FILE="${THIRD_PARTY_SOURCES_FILE:-$PWD/third-party-sources.txt}"

case "$GIT_CLONE_RETRY_COUNT" in
  '' | *[!0-9]* | 0)
    echo "Error: GIT_CLONE_RETRY_COUNT must be a positive integer" >&2
    exit 1
    ;;
esac

resolve_config_file() {
  local config_file="$1"

  if [ -f "$config_file" ]; then
    printf '%s\n' "$config_file"
  elif [ -f "$WORKSPACE/$config_file" ]; then
    printf '%s\n' "$WORKSPACE/$config_file"
  else
    echo "Error: configuration file was not found: $config_file" >&2
    return 1
  fi
}

CONFIG_FILES=()
if [ -n "$DEVICE_CONFIG_FILE" ]; then
  CONFIG_FILES+=("$(resolve_config_file "$DEVICE_CONFIG_FILE")")
elif [ -f .config ]; then
  # Keep direct invocations compatible with an existing OpenWrt .config.
  CONFIG_FILES+=("$PWD/.config")
else
  echo "Error: pass the device config as the first argument or CONFIG_FILE" >&2
  exit 1
fi
CONFIG_FILES+=("$(resolve_config_file "$GENERAL_CONFIG_FILE")")

config_symbol_enabled() {
  local symbol="$1"

  awk -v symbol="$symbol" '
    { sub(/\r$/, "") }
    $0 == symbol "=y" || $0 == symbol "=m" { enabled = 1; next }
    $0 == symbol "=n" || $0 == "# " symbol " is not set" { enabled = 0 }
    END { exit(enabled ? 0 : 1) }
  ' "${CONFIG_FILES[@]}"
}

target_device_package_enabled() {
  local package_name="$1"

  awk -v package_name="$package_name" '
    { sub(/\r$/, "") }
    /^CONFIG_TARGET_DEVICE_PACKAGES_[^=]+="/ {
      packages = $0
      sub(/^[^"]*"/, "", packages)
      sub(/"$/, "", packages)
      count = split(packages, values, /[[:space:]]+/)
      for (i = 1; i <= count; i++) {
        if (values[i] == package_name) {
          found = 1
        }
      }
    }
    END { exit(found ? 0 : 1) }
  ' "${CONFIG_FILES[@]}"
}

package_enabled() {
  local package_name

  for package_name in "$@"; do
    if config_symbol_enabled "CONFIG_PACKAGE_$package_name" || target_device_package_enabled "$package_name"; then
      return 0
    fi
  done

  return 1
}

clone_with_retry() {
  local target_dir="$1"
  local attempt
  shift

  for ((attempt = 1; attempt <= GIT_CLONE_RETRY_COUNT; attempt++)); do
    rm -rf "$target_dir"
    if git clone "$@" "$target_dir"; then
      return 0
    fi

    if [ "$attempt" -lt "$GIT_CLONE_RETRY_COUNT" ]; then
      echo "Git clone failed; retrying ($((attempt + 1))/$GIT_CLONE_RETRY_COUNT): ${*: -1}" >&2
      sleep $((attempt * 2))
    fi
  done

  echo "Error: git clone failed after $GIT_CLONE_RETRY_COUNT attempts: ${*: -1}" >&2
  return 1
}

record_git_revision() {
  local repo_url="$1"
  local branch="$2"
  local checkout_dir="$3"
  local commit
  local revision

  commit="$(git -C "$checkout_dir" rev-parse HEAD)"
  printf -v revision '%s\t%s\t%s' "$repo_url" "$branch" "$commit"
  grep -Fqx -- "$revision" "$THIRD_PARTY_SOURCES_FILE" || printf '%s\n' "$revision" >> "$THIRD_PARTY_SOURCES_FILE"
}

clone_repository() {
  local repo_url="$1"
  local branch="$2"
  local target_dir="$3"

  clone_with_retry "$target_dir" \
    --depth=1 \
    --no-tags \
    --branch "$branch" \
    --single-branch \
    "$repo_url"
  record_git_revision "$repo_url" "$branch" "$target_dir"
}

mkdir -p "$(dirname "$THIRD_PARTY_SOURCES_FILE")"
printf 'Repository\tBranch\tCommit\n' > "$THIRD_PARTY_SOURCES_FILE"

# 修改默认IP & 主机名 & 固件名称 & 编译署名和时间
# 6.18 内核：若 PERF_EVENTS/FTRACE/KPROBES 等被启用，上游尚未收录的 ARM64_BRBE 会变成
# 交互式新符号导致 syncconfig 失败，这里显式关闭（幂等，缺少才追加）。
KCONFIG_618="target/linux/qualcommax/config-6.18"
if [ -f "$KCONFIG_618" ] && ! grep -q 'CONFIG_ARM64_BRBE' "$KCONFIG_618" target/linux/generic/config-6.18 2>/dev/null; then
  echo '# CONFIG_ARM64_BRBE is not set' >> "$KCONFIG_618"
fi
sed -i 's/192.168.1.1/10.0.0.1/g' package/base-files/files/bin/config_generate
grep -qF '10.0.0.1' package/base-files/files/bin/config_generate || {
  echo "Error: 无法修改默认管理地址" >&2
  exit 1
}
sed -i "s/hostname='.*'/hostname='HOMR'/g" package/base-files/files/bin/config_generate
grep -qF "hostname='HOMR'" package/base-files/files/bin/config_generate || {
  echo "Error: 无法修改默认主机名" >&2
  exit 1
}

# 默认启用 Vantage 主题（在 luci-base 注册主题之后执行）
if package_enabled luci-theme-vantage; then
  mkdir -p package/base-files/files/etc/uci-defaults
  cat > package/base-files/files/etc/uci-defaults/99-vantage-theme << 'UCI_EOF'
#!/bin/sh
uci -q set luci.main.mediaurlbase='/luci-static/vantage'
uci -q commit luci
exit 0
UCI_EOF
  chmod +x package/base-files/files/etc/uci-defaults/99-vantage-theme
fi

# 修改默认 WiFi 名称 / 密码 / 加密方式 / 地区
# 覆盖 wifi-scripts 的 ucode 生成器，以及可能存在的 router-tool 出厂预设。
WIFI_UC="package/network/config/wifi-scripts/files/lib/wifi/mac80211.uc"
ROUTER_TOOL="package/emortal/luci-app-router-tool/root/etc/config/router-tool"
if [ -f "$WIFI_UC" ]; then
  sed -i \
    -e "s#\\.ssid='[^']*'#.ssid='Superman'#g" \
    -e "s#\\.key='[^']*'#.key='@1234567890'#g" \
    -e "s#\\.encryption='[^']*'#.encryption='psk2'#g" \
    -e "s#\\.country='[^']*'#.country='US'#g" \
    "$WIFI_UC"
fi
if [ -f "$ROUTER_TOOL" ]; then
  sed -i \
    -e "s/ssid '.*'/ssid 'Superman'/g" \
    -e "s/key '.*'/key '@1234567890'/g" \
    -e "s/encryption '.*'/encryption 'psk2'/g" \
    "$ROUTER_TOOL"
fi
if ! { [ -f "$WIFI_UC" ] && grep -qF ".ssid='Superman'" "$WIFI_UC"; } &&
   ! { [ -f "$ROUTER_TOOL" ] && grep -qF "ssid 'Superman'" "$ROUTER_TOOL"; }; then
  echo "Error: 找不到可注入 SSID/密码 的位置（mac80211.uc / router-tool 写法变了）" >&2
  exit 1
fi
luci_system_js="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/10_system.js"
firmware_version_anchor="_('Firmware Version'), (L.isObject(boardinfo.release) ? boardinfo.release.description + ' / ' : '') + (luciversion || ''),"
grep -Fq "$firmware_version_anchor" "$luci_system_js" || { echo "Error: LuCI firmware version anchor was not found in $luci_system_js" >&2; exit 1; }
sed -i "s#_('Firmware Version'), (L\.isObject(boardinfo\.release) ? boardinfo\.release\.description + ' / ' : '') + (luciversion || ''),# \
            _('Firmware Version'),\n \
            E('span', {}, [\n \
                (L.isObject(boardinfo.release)\n \
                ? boardinfo.release.description + ' / '\n \
                : '') + (luciversion || '') + ' / ',\n \
            E('a', {\n \
                href: 'https://github.com/laipeng668/openwrt-ci-roc/releases',\n \
                target: '_blank',\n \
                rel: 'noopener noreferrer'\n \
                }, [ 'Built by Roc $(date "+%Y-%m-%d %H:%M:%S")' ])\n \
            ]),#" "$luci_system_js"

# Git稀疏克隆，只克隆指定目录到本地
git_sparse_clone() {
  local branch="$1"
  local repourl="$2"
  local repodir
  local sparse_path
  shift 2

  repodir="$(basename "${repourl%.git}")"
  clone_with_retry "$repodir" \
    --depth=1 \
    --no-tags \
    --branch "$branch" \
    --single-branch \
    --filter=blob:none \
    --sparse \
    "$repourl"
  (
    cd "$repodir"
    git sparse-checkout set "$@"
  )
  record_git_revision "$repourl" "$branch" "$repodir"

  for sparse_path in "$@"; do
    rm -rf "package/$(basename "$sparse_path")"
    mv "$repodir/$sparse_path" package/
  done
  rm -rf "$repodir"
}

# Aria2 & nginx & Go & DDNS & frp & UPnP & Wol
rm -rf feeds/packages/lang/golang
git_sparse_clone master https://github.com/laipeng668/packages lang/golang
mv package/golang feeds/packages/lang/golang

if package_enabled luci-app-aria2 aria2; then
  rm -rf feeds/packages/net/aria2
  git_sparse_clone aria2 https://github.com/laipeng668/packages net/aria2
  mv package/aria2 feeds/packages/net/aria2
fi
if package_enabled ariang; then
  rm -rf feeds/packages/net/ariang
  git_sparse_clone ariang https://github.com/laipeng668/packages net/ariang
  mv package/ariang feeds/packages/net/ariang
fi

if package_enabled nginx nginx-full nginx-ssl luci-app-nginx; then
  rm -rf feeds/packages/net/nginx
  git_sparse_clone nginx https://github.com/laipeng668/packages net/nginx
  mv package/nginx feeds/packages/net/nginx
fi

if package_enabled luci-app-ddns ddns-scripts ddns-scripts-cloudflare; then
  rm -rf feeds/packages/net/ddns-scripts
  git_sparse_clone master https://github.com/laipeng668/packages net/ddns-scripts
  mv package/ddns-scripts feeds/packages/net/ddns-scripts
fi
if package_enabled luci-app-ddns; then
  rm -rf feeds/luci/applications/luci-app-ddns
  git_sparse_clone master https://github.com/laipeng668/luci applications/luci-app-ddns
  mv package/luci-app-ddns feeds/luci/applications/luci-app-ddns
fi

if package_enabled frp frpc frps luci-app-frpc luci-app-frps; then
  rm -rf \
    feeds/packages/net/frp
  git_sparse_clone frp-binary https://github.com/laipeng668/packages net/frp
  mv package/frp feeds/packages/net/frp
fi

frp_luci_paths=()
if package_enabled luci-app-frpc; then
  rm -rf feeds/luci/applications/luci-app-frpc
  frp_luci_paths+=(applications/luci-app-frpc)
fi
if package_enabled luci-app-frps; then
  rm -rf feeds/luci/applications/luci-app-frps
  frp_luci_paths+=(applications/luci-app-frps)
fi
if [ "${#frp_luci_paths[@]}" -gt 0 ]; then
  git_sparse_clone frp https://github.com/laipeng668/luci "${frp_luci_paths[@]}"
  for frp_luci_path in "${frp_luci_paths[@]}"; do
    mv "package/$(basename "$frp_luci_path")" "feeds/luci/$frp_luci_path"
  done
fi

if package_enabled luci-app-upnp miniupnpd; then
  rm -rf feeds/packages/net/miniupnpd
  git_sparse_clone master https://github.com/immortalwrt/packages net/miniupnpd
  mv package/miniupnpd feeds/packages/net/miniupnpd
fi
if package_enabled luci-app-upnp; then
  rm -rf feeds/luci/applications/luci-app-upnp
  git_sparse_clone master https://github.com/immortalwrt/luci applications/luci-app-upnp
  mv package/luci-app-upnp feeds/luci/applications/luci-app-upnp
fi

if package_enabled luci-app-wol; then
  rm -rf feeds/luci/applications/luci-app-wol
  git_sparse_clone master https://github.com/immortalwrt/luci applications/luci-app-wol
  mv package/luci-app-wol feeds/luci/applications/luci-app-wol
fi

if package_enabled luci-theme-vantage luci-app-vantage; then
  rm -rf feeds/luci/themes/luci-theme-vantage feeds/luci/applications/luci-app-vantage
  git_sparse_clone main https://github.com/anothaDev/luci-theme-vantage.git \
    luci-theme-vantage luci-app-vantage
fi

if package_enabled luci-app-openlist2 openlist2; then
  clone_repository https://github.com/laipeng668/luci-app-openlist2 main package/openlist2
fi

if package_enabled luci-app-oaf oaf kmod-oaf appfilter open-app-filter; then
  rm -rf feeds/luci/applications/luci-app-appfilter feeds/packages/net/open-app-filter
  git_sparse_clone oaf-6.1 https://github.com/destan19/OpenAppFilter.git \
    luci-app-oaf oaf open-app-filter
fi

if package_enabled luci-app-gecoosac gecoosac; then
  rm -rf feeds/luci/applications/luci-app-gecoosac feeds/packages/net/gecoosac
  git_sparse_clone main https://github.com/VIKINGYFY/packages.git \
    gecoosac luci-app-gecoosac
fi

if package_enabled luci-app-harbor-file; then
  clone_repository https://github.com/destan19/luci-app-harbor-file.git main package/luci-app-harbor-file
fi

if package_enabled luci-app-podman; then
  clone_repository https://github.com/Zerogiven-OpenWRT-Packages/luci-app-podman.git main package/luci-app-podman
fi

if package_enabled honk luci-app-honk; then
  clone_repository https://github.com/kenzok8/openwrt-honk.git v2026.12.24.1 package/openwrt-honk
fi

# 6.18 内核不内建 BTF（内建会让 FIT 内核镜像超过 JDCloud 的 6144k 上限），
# 改从官方 vmlinux-btf 6.18.68 包中提取 BTF 文件注入 rootfs，honk/ebpf 会自动回退读取。
if package_enabled honk; then
  BTF_APK="/tmp/vmlinux-btf-6.18.68-r1-aarch64_cortex-a53.apk"
  BTF_URL="https://github.com/kenzok8/vmlinux-btf/releases/download/latest/vmlinux-btf-6.18.68-r1-aarch64_cortex-a53.apk"
  BTF_SHA256="078e6e6ac79089127a665d0ee34662e83209ef04f2a529fd51b3ea609646f589"
  for attempt in 1 2 3; do
    if curl -fsSL --retry 2 --retry-delay 3 -o "$BTF_APK" "$BTF_URL"; then
      break
    fi
    if [ "$attempt" -eq 3 ]; then
      echo "Error: vmlinux-btf 6.18.68 下载失败" >&2
      exit 1
    fi
    sleep $((attempt * 5))
  done
  echo "${BTF_SHA256}  ${BTF_APK}" | sha256sum -c -
  python3 "$WORKSPACE/scripts/adumpk.py" --tar /tmp/vmlinux-btf.tar "$BTF_APK" > /dev/null
  rm -rf /tmp/vmlinux-btf-root
  mkdir -p /tmp/vmlinux-btf-root
  tar -xf /tmp/vmlinux-btf.tar -C /tmp/vmlinux-btf-root
  btf_dir="package/base-files/files/usr/lib/debug/boot"
  mkdir -p "$btf_dir"
  cp -f /tmp/vmlinux-btf-root/usr/lib/debug/boot/vmlinux "$btf_dir/vmlinux"
  ln -sfn vmlinux "$btf_dir/vmlinux-6.18.68"
  chmod 0644 "$btf_dir/vmlinux"
  [ -s "$btf_dir/vmlinux" ] || {
    echo "Error: vmlinux BTF 注入失败" >&2
    exit 1
  }
fi

# EasyMesh（fxfall zmesh 套件，仅 WiFi 机型）：
#   zmesh        → zmeshd 控制器 / 本机 Wi-Fi 自管 + zmesh-ctl + luci-app-zmesh
#   zmesh-agent  → 受控节点微代理（ZMesh-Ext v1，支持 4-addr 无线回程）
#   zmesh-backhaul → 802.11s 回程（随 zmesh 仓库提供）
# 与主路由 ZWRT（zmesh controller）同源协议，替代早期的 prplMesh 兼容基线。
# JDCloud.NoWiFi 配置不含这些包，不会触发本分支。
if package_enabled zmeshd zmesh-agent; then
  clone_repository https://github.com/fxfall/zmesh.git main package/fxfall-zmesh
  clone_repository https://github.com/fxfall/zmesh-agent.git main package/fxfall-zmesh-agent
fi

if package_enabled luci-app-athena-led luci-i18n-athena-led-zh-cn; then
  clone_repository https://github.com/NONGFAH/luci-app-athena-led main package/luci-app-athena-led
  chmod +x package/luci-app-athena-led/root/etc/init.d/athena_led package/luci-app-athena-led/root/usr/sbin/athena-led
fi

./scripts/feeds update -i -a
./scripts/feeds install -a

# 移除官方 feeds 自带但已弃用的代理插件软链，避免残留进 .config
rm -f package/feeds/luci/luci-app-passwall \
      package/feeds/luci/luci-app-passwall2 \
      package/feeds/luci/luci-app-openclash
