#!/usr/bin/env bash
set -euo pipefail

# 1. Windows D 盘在 Linux 下的挂载路径（请按实际路径修改，例如 /media/ubuntu/娱乐 或 /mnt/d）
D_PATH="${D_PATH:-/media/demo/娱乐}"
REPO="$D_PATH/Codes/Temp/ra80v2-nss-build"
EXT4_IMG="$D_PATH/Codes/Temp/openwrt-build.ext4"
WORK="/mnt/openwrt"
OW="$WORK/openwrt"
FORCE_UNSAFE_CONFIGURE=1

if [ ! -d "$REPO" ]; then
    echo "错误: 未找到仓库目录 $REPO，请检查 D_PATH ($D_PATH) 是否已正确挂载！"
    exit 1
fi

# 2. 首次运行时自动安装基础编译依赖
if ! command -v dtc >/dev/null 2>&1 || ! command -v mkimage >/dev/null 2>&1 || ! command -v swig >/dev/null 2>&1; then
    echo ">>> 正在安装编译依赖包..."
    sudo apt-get update -qq
    sudo apt-get install -y --no-install-recommends \
        build-essential ccache clang flex bison g++ gawk gcc-multilib g++-multilib \
        gettext git libncurses-dev libssl-dev python3-setuptools rsync swig \
        unzip zlib1g-dev file wget zstd libelf-dev \
        u-boot-tools device-tree-compiler ca-certificates
fi

# 3. 创建（首次）并挂载 40GB ext4 虚拟编译盘
sudo mkdir -p "$WORK"
if ! mountpoint -q "$WORK"; then
    if [ ! -f "$EXT4_IMG" ]; then
        echo ">>> 首次运行：正在创建 40GB ext4 稀疏虚拟磁盘 $EXT4_IMG ..."
        truncate -s 40G "$EXT4_IMG"
        mkfs.ext4 -F "$EXT4_IMG"
    fi
    echo ">>> 正在挂载 $EXT4_IMG 到 $WORK ..."
    sudo mount -o loop "$EXT4_IMG" "$WORK"
    sudo chown -R "demo:demo" "$WORK"
fi

cd "$WORK"

# 4. 拉取 OpenWrt v25.12.5 源码（已存在则跳过）
if [ ! -d "$OW/.git" ]; then
    echo ">>> 正在拉取 OpenWrt v25.12.5 源码..."
    git clone --depth 1 --branch v25.12.5 https://github.com/openwrt/openwrt.git "$OW"
fi

# 5. 同步本项目补丁、NSS feed、rootfs 覆盖层与种子配置 (RESEED=1 确保最新配置生效)
echo ">>> 正在同步 ra80v2-nss-build 补丁与配置..."
RESEED=1 bash "$REPO/scripts/setup.sh" "$OW"

# 6. 集成 SONiC Fullcone NAT（幂等：已打过补丁则自动跳过）
if [ ! -d "$WORK/fullcone/.git" ]; then
    git clone --depth 1 https://github.com/mufeng05/openwrt-sonic-fullcone.git "$WORK/fullcone"
fi
if [ ! -f "$OW/package/network/config/firewall4/patches/001-firewall4-add-fullcone-support.patch" ] && \
   ! grep -q 'fullcone' "$OW/package/network/config/firewall4/Makefile" 2>/dev/null; then
    echo ">>> 正在集成 SONiC Fullcone NAT..."
    ( cd "$OW" && bash "$WORK/fullcone/add_sonic_fullcone.sh" )
fi

# 7. 集成 Vantage 主题及 ImmortalWrt 插件（移除旧版 vantage-traffic）
if [ ! -d "$WORK/vantage/.git" ]; then
    git clone --depth 1 https://github.com/anothaDev/luci-theme-vantage.git "$WORK/vantage"
fi
rm -rf "$OW/feeds/luci/applications/luci-app-vantage-traffic"
cp -a "$WORK/vantage/luci-theme-vantage" "$OW/feeds/luci/themes/"
cp -a "$WORK/vantage/luci-app-vantage" "$OW/feeds/luci/applications/"
mkdir -p "$OW/files/etc/apk/keys"
if [ ! -f "$OW/files/etc/apk/keys/vantage-signing.pem" ]; then
    wget -qO "$OW/files/etc/apk/keys/vantage-signing.pem" \
        https://anothadev.github.io/luci-theme-vantage/vantage-signing.pem
fi
echo "c8a6c83eeb49ca2407932fb5e95785776128cef87db75ebaea0fe4171eee2157  $OW/files/etc/apk/keys/vantage-signing.pem" | sha256sum -c -

if [ ! -d "$WORK/imm-luci/.git" ]; then
    git clone --depth 1 --filter=blob:none --sparse https://github.com/immortalwrt/luci.git "$WORK/imm-luci"
    git -C "$WORK/imm-luci" sparse-checkout set \
        applications/luci-app-autoreboot \
        applications/luci-app-cpufreq \
        applications/luci-app-ramfree
fi
for app in luci-app-autoreboot luci-app-cpufreq luci-app-ramfree; do
    cp -a "$WORK/imm-luci/applications/$app" "$OW/feeds/luci/applications/"
done

if [ ! -d "$WORK/imm-core/.git" ]; then
    git clone --depth 1 --filter=blob:none --sparse https://github.com/immortalwrt/immortalwrt.git "$WORK/imm-core"
    git -C "$WORK/imm-core" sparse-checkout set package/emortal/cpufreq
fi
mkdir -p "$OW/package/emortal"
cp -a "$WORK/imm-core/package/emortal/cpufreq" "$OW/package/emortal/"
sed -i 's|"qualcommax/ipq60xx"|"qualcommax/ipq50xx"\|\\\n\t"qualcommax/ipq60xx"|' \
    "$OW/package/emortal/cpufreq/files/cpufreq.uci" 2>/dev/null || true

# 8. 刷新 LuCI feed 并写入完整附加配置（与 GitHub Actions build.yml 100% 一致）
cd "$OW"
./scripts/feeds update -i luci
./scripts/feeds install -a -p luci
cat >> .config << 'EOC'
CONFIG_PACKAGE_luci-theme-vantage=y
CONFIG_PACKAGE_luci-app-vantage=y
CONFIG_PACKAGE_luci-i18n-vantage-theme-zh-cn=y
CONFIG_PACKAGE_luci-i18n-vantage-zh-cn=y
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-i18n-upnp-zh-cn=y
CONFIG_PACKAGE_luci-app-ttyd=y
CONFIG_PACKAGE_luci-i18n-ttyd-zh-cn=y
CONFIG_PACKAGE_cpufreq=y
CONFIG_PACKAGE_luci-app-cpufreq=y
CONFIG_PACKAGE_luci-i18n-cpufreq-zh-cn=y
CONFIG_PACKAGE_luci-app-autoreboot=y
CONFIG_PACKAGE_luci-i18n-autoreboot-zh-cn=y
CONFIG_PACKAGE_luci-app-ramfree=y
CONFIG_PACKAGE_luci-i18n-ramfree-zh-cn=y
CONFIG_PACKAGE_smartdns=y
CONFIG_PACKAGE_luci-app-smartdns=y
CONFIG_PACKAGE_luci-i18n-smartdns-zh-cn=y
CONFIG_PACKAGE_kmod-qca-nss-drv-qdisc=y
CONFIG_PACKAGE_kmod-qca-nss-drv-igs=y
CONFIG_PACKAGE_sqm-scripts=y
CONFIG_PACKAGE_sqm-scripts-nss=y
CONFIG_PACKAGE_luci-app-sqm=y
CONFIG_PACKAGE_luci-i18n-sqm-zh-cn=y
CONFIG_PACKAGE_kmod-zram=y
CONFIG_KERNEL_ZRAM_BACKEND_LZO=y
CONFIG_KERNEL_ZRAM_BACKEND_LZ4=y
CONFIG_KERNEL_ZRAM_BACKEND_ZSTD=y
CONFIG_KERNEL_ZRAM_DEF_COMP_ZSTD=y
CONFIG_PACKAGE_kmod-lib-lzo=y
CONFIG_PACKAGE_kmod-lib-lz4=y
CONFIG_PACKAGE_kmod-lib-zstd=y
CONFIG_DEVEL=y
CONFIG_CCACHE=y
EOC
make defconfig

missing=0
for sym in \
    CONFIG_TARGET_qualcommax_ipq50xx_DEVICE_xiaomi_ax3000-v2 \
    CONFIG_PACKAGE_kmod-qca-nss-drv \
    CONFIG_PACKAGE_kmod-qca-nss-ecm \
    CONFIG_NSS_DRV_WIFIOFFLOAD_ENABLE \
    CONFIG_NSS_FIRMWARE_VERSION_12_5 \
    CONFIG_NSS_MEM_PROFILE_MEDIUM \
    CONFIG_PACKAGE_kmod-qca-nss-drv-qdisc \
    CONFIG_PACKAGE_kmod-qca-nss-drv-igs \
    CONFIG_PACKAGE_sqm-scripts-nss \
    CONFIG_PACKAGE_luci-app-sqm \
    CONFIG_PACKAGE_kmod-zram \
    CONFIG_KERNEL_ZRAM_BACKEND_LZO \
    CONFIG_KERNEL_ZRAM_BACKEND_LZ4 \
    CONFIG_KERNEL_ZRAM_BACKEND_ZSTD \
    CONFIG_KERNEL_ZRAM_DEF_COMP_ZSTD
do
    grep -q "^${sym}=y" .config || { echo "错误: 关键配置项缺失: $sym"; missing=1; }
done
[ "$missing" = 0 ] || exit 1

# 9. 若已经是增量编译环境，先重编 mac80211 (确保 ath11k 新补丁重新解包编译)
if [ -d "$OW/build_dir/target-aarch64_cortex-a53_musl" ]; then
    echo ">>> 检测到已有编译树，正在重编 mac80211 以应用最新无线补丁..."
    make package/kernel/mac80211/clean
fi

# 10. 下载源码并满核编译
echo ">>> 正在检查并下载缺失源码包..."
make download -j20
find dl -size -1024c -type f -print -delete || true

echo ">>> 开始满核编译 (make -j$(nproc))..."
make -j"$(nproc)" || {
    echo ">>> 并行编译出现错误，自动切换单线程输出详细日志 (make -j1 V=s)..."
    make -j1 V=s
}

# 11. 将编译产物拷贝回 Windows D:\Codes\Temp
echo ">>> 编译成功！正在将固件拷贝到 $D_PATH/Codes/Temp/ ..."
cp -v bin/targets/qualcommax/ipq50xx/*xiaomi_ax3000-v2* "$D_PATH/Codes/Temp/"
echo ">>> 全部完成！"
