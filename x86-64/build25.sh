#!/bin/bash
# ImmortalWrt 25.12.x ImageBuilder build script (home-gw migration branch).
# Safe for local/rootless podman use:
#   - no PPPoE or other credentials are generated, printed, or embedded
#   - all paths are parameterized via WORKDIR
#   - local packages / files overlays are copied into the ImageBuilder tree
#   - no unpinned third-party git clone or wget is performed

set -euo pipefail

WORKDIR="${WORKDIR:-$(cd "$(dirname "$0")" && pwd)}"
ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-2048}"
INCLUDE_DOCKER="${INCLUDE_DOCKER:-no}"
EXTRA_FILES_DIR="${EXTRA_FILES_DIR:-}"
LOCAL_PACKAGES_DIR="${LOCAL_PACKAGES_DIR:-}"
OUT_DIR="${OUT_DIR:-}"
MAKE_MANIFEST="${MAKE_MANIFEST:-1}"

cd "$WORKDIR"

# This migration build uses an explicit package list below. Do not source the
# shared multi-platform shell/apk-custom-packages.sh, which belongs to the
# rockchip/sunxi/mediatek builders and would pull in unrelated packages.
CUSTOM_PACKAGES="${CUSTOM_PACKAGES:-}"

echo "Building home-gw migration image in $WORKDIR"
echo "ROOTFS_PARTSIZE=${ROOTFS_PARTSIZE}MB"
echo "Include Docker: ${INCLUDE_DOCKER}"
echo "Extra packages: ${CUSTOM_PACKAGES:-<none>}"

mkdir -p "$WORKDIR/files"
if [ -n "$EXTRA_FILES_DIR" ]; then
    [ -d "$EXTRA_FILES_DIR" ] || {
        echo "Extra files directory not found: $EXTRA_FILES_DIR" >&2
        exit 1
    }
    if ! EXTRA_SYMLINKS="$(find "$EXTRA_FILES_DIR" -type l -print)"; then
        echo "Refusing: failed to scan extra files for symlinks" >&2
        exit 1
    fi
    if [ -n "$EXTRA_SYMLINKS" ]; then
        echo "Refusing: extra files overlay must not contain symlinks" >&2
        exit 1
    fi
    for spec in \
        "etc/uci-defaults/99-home-gw.sh:${EXPECTED_HOME_GW_SH_SHA256:-}" \
        "etc/uci-defaults/97-nikki-feed.sh:${EXPECTED_NIKKI_FEED_SH_SHA256:-}"; do
        protected="${spec%%:*}"
        expected_hash="${spec#*:}"
        if [ -e "$EXTRA_FILES_DIR/$protected" ]; then
            actual_hash="$(sha256sum "$EXTRA_FILES_DIR/$protected" | awk '{print $1}')"
            if [ -z "$expected_hash" ] || [ "$actual_hash" != "$expected_hash" ]; then
                echo "Refusing: extra files may not override protected script: $protected" >&2
                exit 1
            fi
        fi
    done
    if [ -d "$EXTRA_FILES_DIR/etc/config" ]; then
        if ! EXTRA_CREDS="$(find "$EXTRA_FILES_DIR/etc/config" -type f -exec awk '
            $1 == "option" {
                key=$2
                gsub(/["\047]/, "", key)
                if (key ~ /^(username|password|pass|token|psk|private_key|secret|authkey|auth_key|webui_pass|remote_mgmt_pass)$/) {
                    value=$3
                    gsub(/["\047]/, "", value)
                    if (value != "") {
                        print FILENAME
                        exit 0
                    }
                }
            }
        ' {} +)"; then
            echo "Refusing: failed to scan extra files UCI configs" >&2
            exit 1
        fi
        if [ -n "$EXTRA_CREDS" ]; then
            echo "Refusing: extra files contain a non-empty credential UCI option" >&2
            exit 1
        fi
    fi
    if EXTRA_KEYS="$(grep -RIlE -- '-----BEGIN ([A-Z0-9]+ )?PRIVATE KEY-----|tskey-auth-[[:alnum:]_-]+' "$EXTRA_FILES_DIR")"; then
        if [ -n "$EXTRA_KEYS" ]; then
            echo "Refusing: extra files contain private-key/AuthKey material" >&2
            exit 1
        fi
    else
        grep_rc=$?
        if [ "$grep_rc" != "1" ]; then
            echo "Refusing: failed to scan extra files for key material" >&2
            exit 1
        fi
    fi
    cp -a "$EXTRA_FILES_DIR"/. "$WORKDIR/files/"
fi

LOCAL_MOSDNS=0
EXPECTED_LOCAL_APKS="geo2txt-1.0.0-r1.apk luci-app-mosdns-1.7.15-r1.apk luci-i18n-mosdns-zh-cn-26.255.53985~73981c0.apk mosdns-5.3.4-r15.apk"
LOCAL_APK_SPECS="
geo2txt-1.0.0-r1.apk:a983359c1a3051e0a4318c792b82b74d5d3cabe2777ad846c811ca424350991c
luci-app-mosdns-1.7.15-r1.apk:d483c6f0b78eff5e4e21ec66820f31d0a6189a18b81f01e2330093c09bb73c98
luci-i18n-mosdns-zh-cn-26.255.53985~73981c0.apk:3654cc2491c5487686a4a632f68958de386c84a444d18aba6bfe3400d6aafccd
mosdns-5.3.4-r15.apk:f0f19175792a51f6e3999f9921e55239a1ee4ceedc8315b3d03d2b45c899cd2f
"
if [ -n "$LOCAL_PACKAGES_DIR" ]; then
    [ -d "$LOCAL_PACKAGES_DIR" ] || {
        echo "Local package directory not found: $LOCAL_PACKAGES_DIR" >&2
        exit 1
    }
    for apk in "$LOCAL_PACKAGES_DIR"/*.apk; do
        [ -e "$apk" ] || continue
        name="${apk##*/}"
        case " $EXPECTED_LOCAL_APKS " in
            *" $name "*) ;;
            *) echo "Refusing unlisted local APK: $name" >&2; exit 1 ;;
        esac
    done
    [ -f "$LOCAL_PACKAGES_DIR/SHA256SUMS" ] || {
        echo "Local package SHA256SUMS is required" >&2
        exit 1
    }
    (cd "$LOCAL_PACKAGES_DIR" && sha256sum -c SHA256SUMS)
    mkdir -p "$WORKDIR/packages"
    for spec in $LOCAL_APK_SPECS; do
        name="${spec%%:*}"
        expected_hash="${spec#*:}"
        [ -f "$LOCAL_PACKAGES_DIR/$name" ] || {
            echo "Missing required local APK: $name" >&2
            exit 1
        }
        actual_hash="$(sha256sum "$LOCAL_PACKAGES_DIR/$name" | awk '{print $1}')"
        if [ "$actual_hash" != "$expected_hash" ]; then
            echo "Local APK hash mismatch: $name" >&2
            exit 1
        fi
        cp -a "$LOCAL_PACKAGES_DIR/$name" "$WORKDIR/packages/"
    done
    LOCAL_MOSDNS=1
fi

# Nikki third-party feed (signed, x86_64 OpenWrt 25.12). The key is mandatory:
# a home-gw image must never silently degrade to a build without Nikki.
NIKKI_FEED_URL="https://nikkinikki.pages.dev/openwrt-25.12/x86_64/nikki/packages.adb"
NIKKI_KEY="$WORKDIR/files/etc/apk/keys/nikki.pem"
if [ ! -f "$NIKKI_KEY" ]; then
    echo "Nikki feed key not found at $NIKKI_KEY" >&2
    exit 1
fi
if ! grep -q '^-----BEGIN PUBLIC KEY-----' "$NIKKI_KEY" || \
   grep -q 'PRIVATE KEY' "$NIKKI_KEY"; then
    echo "Refusing: Nikki key must be a PEM public key" >&2
    exit 1
fi
mkdir -p "$WORKDIR/keys"
cp -f "$NIKKI_KEY" "$WORKDIR/keys/nikki.pem"
touch "$WORKDIR/repositories"
if ! grep -qxF "$NIKKI_FEED_URL" "$WORKDIR/repositories"; then
    echo "$NIKKI_FEED_URL" >> "$WORKDIR/repositories"
fi
echo "Nikki feed enabled: $NIKKI_FEED_URL"

# Local third-party APKs are SHA-256-pinned by the caller and ImageBuilder signs
# its local package index. Never disable signature checks for any source.
if [ ! -f "$WORKDIR/.config" ] || \
   ! grep -qx 'CONFIG_SIGNATURE_CHECK=y' "$WORKDIR/.config" || \
   grep -q '^# CONFIG_SIGNATURE_CHECK is not set' "$WORKDIR/.config"; then
    echo "Refusing build: CONFIG_SIGNATURE_CHECK=y is required and unambiguous" >&2
    exit 1
fi

# Build only the BIOS squashfs-combined image (plus kernel/rootfs needed for it)
# unless the caller explicitly requests all image formats.
if [ "${MINIMAL_IMAGES:-1}" = "1" ] && [ -f "$WORKDIR/.config" ]; then
    sed -i -E \
        -e 's/^CONFIG_TARGET_ROOTFS_TARGZ=y/# CONFIG_TARGET_ROOTFS_TARGZ is not set/' \
        -e 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' \
        -e 's/^CONFIG_GRUB_EFI_IMAGES=y/# CONFIG_GRUB_EFI_IMAGES is not set/' \
        -e 's/^CONFIG_QCOW2_IMAGES=y/# CONFIG_QCOW2_IMAGES is not set/' \
        -e 's/^CONFIG_VDI_IMAGES=y/# CONFIG_VDI_IMAGES is not set/' \
        -e 's/^CONFIG_VMDK_IMAGES=y/# CONFIG_VMDK_IMAGES is not set/' \
        -e 's/^CONFIG_VHDX_IMAGES=y/# CONFIG_VHDX_IMAGES is not set/' \
        "$WORKDIR/.config"
fi

PACKAGES=""
# Base utilities / LuCI
PACKAGES="$PACKAGES curl ca-bundle ca-certificates bash ethtool ip-full yq sudo"
PACKAGES="$PACKAGES luci-i18n-base-zh-cn luci-app-firewall luci-i18n-firewall-zh-cn"
PACKAGES="$PACKAGES luci-theme-argon luci-app-argon-config luci-i18n-argon-config-zh-cn"
PACKAGES="$PACKAGES luci-i18n-package-manager-zh-cn luci-app-diskman luci-i18n-diskman-zh-cn"
PACKAGES="$PACKAGES luci-app-ramfree luci-i18n-ramfree-zh-cn"
PACKAGES="$PACKAGES ttyd luci-app-ttyd luci-i18n-ttyd-zh-cn openssh-sftp-server"
PACKAGES="$PACKAGES dnsmasq-full ppp ppp-mod-pppoe"

# Network services
PACKAGES="$PACKAGES ddns-go luci-app-ddns-go luci-i18n-ddns-go-zh-cn"
PACKAGES="$PACKAGES tailscale luci-app-tailscale-community luci-i18n-tailscale-community-zh-cn"
PACKAGES="$PACKAGES socat luci-compat luci-lua-runtime"
PACKAGES="$PACKAGES miniupnpd-nftables luci-app-upnp luci-i18n-upnp-zh-cn"
PACKAGES="$PACKAGES nlbwmon luci-app-nlbwmon luci-i18n-nlbwmon-zh-cn"
PACKAGES="$PACKAGES samba4-server luci-app-samba4 luci-i18n-samba4-zh-cn"
PACKAGES="$PACKAGES vlmcsd luci-app-vlmcsd luci-i18n-vlmcsd-zh-cn"
PACKAGES="$PACKAGES watchcat luci-app-watchcat luci-i18n-watchcat-zh-cn"
PACKAGES="$PACKAGES hd-idle luci-app-hd-idle luci-i18n-hd-idle-zh-cn"
PACKAGES="$PACKAGES netdata luci-app-netdata luci-i18n-netdata-zh-cn"
PACKAGES="$PACKAGES avahi-dbus-daemon wsdd2 etherwake"

# Kernel / storage / sysctl support
PACKAGES="$PACKAGES kmod-nft-fullcone kmod-tcp-bbr kmod-sched kmod-tun"
PACKAGES="$PACKAGES kmod-nf-conntrack-netlink kmod-igc"
PACKAGES="$PACKAGES zram-swap kmod-zram"

# Nikki transparent proxy (Mihomo) and its kernel dependencies.
PACKAGES="$PACKAGES nikki luci-app-nikki luci-i18n-nikki-zh-cn mihomo-meta"
PACKAGES="$PACKAGES kmod-inet-diag kmod-nft-socket kmod-nft-tproxy kmod-dummy"

# Local packages (mosdns + LuCI from sbwml 25.12 release).
# v2ray-geoip/geosite are intentionally taken from the signed 25.12 feed; the
# older pinned local copies would lose apk version comparison anyway.
if [ "$LOCAL_MOSDNS" = "1" ]; then
    PACKAGES="$PACKAGES mosdns luci-app-mosdns luci-i18n-mosdns-zh-cn v2ray-geoip v2ray-geosite"
fi

# LuCI apps shipped as files overlays (no apk in official feeds)
# luci-app-socat, luci-app-wolplus, luci-app-natfrp

PACKAGES="$PACKAGES ${CUSTOM_PACKAGES:-}"

if [ "$INCLUDE_DOCKER" = "yes" ]; then
    PACKAGES="$PACKAGES luci-i18n-dockerman-zh-cn"
fi

echo "$(date '+%Y-%m-%d %H:%M:%S') - Building image with packages:"
echo "$PACKAGES"

make image \
    PROFILE="generic" \
    PACKAGES="$PACKAGES" \
    FILES="$WORKDIR/files" \
    ROOTFS_PARTSIZE="$ROOTFS_PARTSIZE"

if [ -n "$OUT_DIR" ]; then
    mkdir -p "$OUT_DIR"
    cp -a "$WORKDIR"/bin/targets/x86/64/*squashfs-combined.img.gz "$OUT_DIR"/
    if [ "$MAKE_MANIFEST" = "1" ]; then
        make manifest PROFILE="generic" PACKAGES="$PACKAGES" > "$OUT_DIR/manifest.txt"
        for pkg in nikki luci-app-nikki luci-i18n-nikki-zh-cn mihomo-meta \
                   mosdns luci-app-mosdns luci-i18n-mosdns-zh-cn; do
            if ! awk -v pkg="$pkg" '$1 == pkg {found=1} END {exit !found}' "$OUT_DIR/manifest.txt"; then
                echo "Required package missing from manifest: $pkg" >&2
                exit 1
            fi
        done
    fi
    cat > "$OUT_DIR/build-info.txt" <<EOF
built_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
source_revision=${SOURCE_REVISION:-unknown}
source_dirty=${SOURCE_DIRTY:-unknown}
imagebuilder_image=${IMAGEBUILDER_IMAGE:-unknown}
imagebuilder_digest=${IMAGEBUILDER_DIGEST:-unknown}
rootfs_partsize_mib=$ROOTFS_PARTSIZE
signature_check=required
nikki_feed=$NIKKI_FEED_URL
nikki_key_sha256=$(sha256sum "$NIKKI_KEY" | awk '{print $1}')
EOF
    (cd "$OUT_DIR" && sha256sum ./*.img.gz ./*.txt > SHA256SUMS)
fi

echo "$(date '+%Y-%m-%d %H:%M:%S') - Build completed successfully."
