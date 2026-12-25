#!/usr/bin/env bash
# Build the home-gw ImmortalWrt 25.12.2 migration image locally with podman.
# Non-secret config templates and the custom dropbear binaries come from a
# private overlay outside this repository. No credentials are embedded.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PRIV="${HOME_GW_PRIVATE:-$HOME/.config/home-gw}"
OVERLAY="${HOME_GW_OVERLAY:-$PRIV/private-overlay}"
LOCAL_PKGS="${HOME_GW_LOCAL_PACKAGES:-$PRIV/local-packages}"
BUILD_ROOT="${HOME_GW_BUILD_ROOT:-$HOME/.cache/home-gw-build}"
IMAGE="docker.io/immortalwrt/imagebuilder:x86-64-openwrt-25.12.2"
IMAGE="${HOME_GW_IMAGEBUILDER:-$IMAGE}"
ROOTFS_SIZE="${ROOTFS_PARTSIZE:-2048}"

if [ ! -d "$OVERLAY" ]; then
    echo "Private overlay not found: $OVERLAY" >&2
    exit 1
fi

# The private overlay must never contain live credentials or state. Runtime
# secrets belong in ~/.config/home-gw/secrets and are injected in the
# maintenance window.
if ! DENIED_FILES="$(find "$OVERLAY" -type f \( \
        -name '*.key' -o -name '*.pem' -o -name 'authorized_keys' \
        -o -name 'tailscaled.state' -o -name 'config.json' \
        -o -name 'ddns-go-config.yaml' -o -name 'root.hash' \
        -o -name 'dropbear_*_host_key' \
        -o -path '*/etc/ddns-go/config.yaml' \) -print)"; then
    echo "Refusing: failed to scan private overlay filenames" >&2
    exit 1
fi
if [ -n "$DENIED_FILES" ]; then
    echo "Refusing: private overlay contains credential/state files; move them to secrets/" >&2
    exit 1
fi
if ! SYMLINK_FILES="$(find "$OVERLAY" -type l -print)"; then
    echo "Refusing: failed to scan private overlay symlinks" >&2
    exit 1
fi
if [ -n "$SYMLINK_FILES" ]; then
    echo "Refusing: private overlay must not contain symlinks" >&2
    exit 1
fi
for protected in etc/uci-defaults/99-home-gw.sh etc/uci-defaults/97-nikki-feed.sh; do
    if [ -e "$OVERLAY/$protected" ]; then
        echo "Refusing: private overlay may not override protected script: $protected" >&2
        exit 1
    fi
done

# Catch credentials embedded in otherwise expected UCI templates without
# printing any values. Empty username/password fields are allowed; live ones
# belong only in the maintenance-window secrets directory. Option names may be
# quoted in UCI files, so normalize them before matching.
scan_uci_credentials() {
    scan_root="$1"
    [ -d "$scan_root/etc/config" ] || return 0
    if ! UCI_CREDENTIAL_FILES="$(find "$scan_root/etc/config" -type f -exec awk '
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
        echo "Refusing: failed to scan UCI configs under $scan_root" >&2
        return 1
    fi
    if [ -n "$UCI_CREDENTIAL_FILES" ]; then
        echo "Refusing: $scan_root contains a non-empty credential UCI option" >&2
        return 1
    fi
}
scan_uci_credentials "$OVERLAY" || exit 1

# Detect common private-key and Tailscale AuthKey material regardless of name.
# grep status 1 means no match; any other error is a failed scan, not a pass.
scan_key_material() {
    scan_root="$1"
    if KEY_MATERIAL_FILES="$(grep -RIlE -- '-----BEGIN ([A-Z0-9]+ )?PRIVATE KEY-----|tskey-auth-[[:alnum:]_-]+' "$scan_root")"; then
        if [ -n "$KEY_MATERIAL_FILES" ]; then
            echo "Refusing: $scan_root contains private-key/AuthKey material" >&2
            return 1
        fi
    else
        grep_rc=$?
        if [ "$grep_rc" != "1" ]; then
            echo "Refusing: failed to scan $scan_root for key material" >&2
            return 1
        fi
    fi
}
scan_key_material "$OVERLAY" || exit 1
scan_key_material "$REPO_DIR/files" || exit 1
scan_uci_credentials "$REPO_DIR/files" || exit 1

# The real mosdns upstreams are provisioned later. Every upstream in the
# repository-side private template must remain the reviewed loopback placeholder.
MOSDNS_TEMPLATE="$OVERLAY/etc/mosdns/config_custom.yaml"
if [ ! -r "$MOSDNS_TEMPLATE" ] || ! grep -qF 'https://127.0.0.1:1/placeholder' "$MOSDNS_TEMPLATE"; then
    echo "Refusing: mosdns template must contain the sanitized placeholder upstream" >&2
    exit 1
fi
if ! BAD_MOSDNS_UPSTREAM="$(awk '
    /^[[:space:]]*addr:/ && $0 !~ /^[[:space:]]*addr:[[:space:]]*"127\.0\.0\.1:(1\/placeholder|5354)"[[:space:]]*$/ {bad=1}
    END {if (bad) print "yes"}
' "$MOSDNS_TEMPLATE")"; then
    echo "Refusing: failed to parse mosdns template upstreams" >&2
    exit 1
fi
if [ -n "$BAD_MOSDNS_UPSTREAM" ]; then
    echo "Refusing: mosdns template upstreams may only be the sanitized placeholder or loopback dnsmasq 5354" >&2
    exit 1
fi
if MOSDNS_URLS="$(grep -oE "https?://[^\"'[:space:]]+" "$MOSDNS_TEMPLATE")"; then
    :
else
    grep_rc=$?
    if [ "$grep_rc" != "1" ]; then
        echo "Refusing: failed to scan mosdns template URLs" >&2
        exit 1
    fi
    MOSDNS_URLS=""
fi
BAD_MOSDNS_URL=0
while IFS= read -r url; do
    [ -z "$url" ] && continue
    if [ "$url" != "https://127.0.0.1:1/placeholder" ]; then
        BAD_MOSDNS_URL=1
    fi
done <<EOF
$MOSDNS_URLS
EOF
if [ "$BAD_MOSDNS_URL" != "0" ]; then
    echo "Refusing: mosdns template contains a non-placeholder URL" >&2
    exit 1
fi
MOSDNS_UCI="$OVERLAY/etc/config/mosdns"
if [ -f "$MOSDNS_UCI" ]; then
    BAD_MOSDNS_UCI="$(awk '
        $1 == "list" && $2 == "remote_dns" {
            value=$3
            gsub(/["\047]/, "", value)
            if (value != "https://127.0.0.1:1/placeholder") bad=1
        }
        END {if (bad) print "yes"}
    ' "$MOSDNS_UCI")"
    if [ -n "$BAD_MOSDNS_UCI" ]; then
        echo "Refusing: mosdns UCI remote_dns must use only the placeholder upstream" >&2
        exit 1
    fi
fi

# Dropbear overlay binaries must match the SDK build (ECDSA P-384 support).
DROPBEAR_BIN_SHA256="37a9ec023867e7341ef005af6e0777a0593a83a4787614baaaf8534720874f2e"
for f in usr/sbin/dropbear usr/bin/dropbearkey usr/bin/dbclient; do
    if [ ! -f "$OVERLAY/$f" ]; then
        echo "Missing custom dropbear binary in overlay: $OVERLAY/$f" >&2
        exit 1
    fi
    printf '%s  %s\n' "$DROPBEAR_BIN_SHA256" "$OVERLAY/$f" | sha256sum -c - >/dev/null
done

STAGE="$BUILD_ROOT/stage"
OUT="$BUILD_ROOT/out"
rm -rf "$STAGE" "$OUT"
mkdir -p "$STAGE/files" "$STAGE/local-packages" "$OUT"
chmod 700 "$BUILD_ROOT" "$STAGE" "$OUT" 2>/dev/null || true

# Merge repository non-secret files with the private overlay (overlay wins).
cp -a "$REPO_DIR/files/." "$STAGE/files/"
cp -a "$OVERLAY/." "$STAGE/files/"
find "$STAGE/files" -type f -name '*.sh' -exec chmod 755 {} +
find "$STAGE/files" -type f -path '*/etc/init.d/*' -exec chmod 755 {} +
find "$STAGE/files" -type f -path '*/etc/uci-defaults/*' -exec chmod 755 {} +

# Local packages are pinned by SHA-256 (sbwml/luci-app-mosdns 25.12 release).
# Use an exact allowlist: an unlisted APK must fail the build, not enter the
# locally signed ImageBuilder repository without independent authentication.
cat > "$STAGE/local-packages/SHA256SUMS" <<'EOF'
a983359c1a3051e0a4318c792b82b74d5d3cabe2777ad846c811ca424350991c  geo2txt-1.0.0-r1.apk
d483c6f0b78eff5e4e21ec66820f31d0a6189a18b81f01e2330093c09bb73c98  luci-app-mosdns-1.7.15-r1.apk
3654cc2491c5487686a4a632f68958de386c84a444d18aba6bfe3400d6aafccd  luci-i18n-mosdns-zh-cn-26.255.53985~73981c0.apk
f0f19175792a51f6e3999f9921e55239a1ee4ceedc8315b3d03d2b45c899cd2f  mosdns-5.3.4-r15.apk
EOF
[ -d "$LOCAL_PKGS" ] || {
    echo "Local package directory not found: $LOCAL_PKGS" >&2
    exit 1
}
mapfile -t EXPECTED_APKS < <(awk '{print $2}' "$STAGE/local-packages/SHA256SUMS")
for apk in "$LOCAL_PKGS"/*.apk; do
    [ -e "$apk" ] || continue
    name="${apk##*/}"
    allowed=0
    for expected in "${EXPECTED_APKS[@]}"; do
        if [ "$name" = "$expected" ]; then
            allowed=1
            break
        fi
    done
    if [ "$allowed" != "1" ]; then
        echo "Refusing unlisted local APK: $name" >&2
        exit 1
    fi
done
for name in "${EXPECTED_APKS[@]}"; do
    if [ ! -f "$LOCAL_PKGS/$name" ]; then
        echo "Missing required local APK: $name" >&2
        exit 1
    fi
    cp -a "$LOCAL_PKGS/$name" "$STAGE/local-packages/"
done
(cd "$STAGE/local-packages" && sha256sum -c SHA256SUMS)

EXPECTED_HOME_GW_SH_SHA256="$(sha256sum "$REPO_DIR/files/etc/uci-defaults/99-home-gw.sh" | awk '{print $1}')"
EXPECTED_NIKKI_FEED_SH_SHA256="$(sha256sum "$REPO_DIR/files/etc/uci-defaults/97-nikki-feed.sh" | awk '{print $1}')"
SOURCE_REVISION="$(git -C "$REPO_DIR" rev-parse HEAD)"
SOURCE_DIRTY=no
if [ -n "$(git -C "$REPO_DIR" status --porcelain)" ]; then
    SOURCE_DIRTY=yes
fi
BUILDER_DIGEST="$(podman image inspect "$IMAGE" --format '{{.Digest}}' 2>/dev/null || echo unknown)"

echo "ImageBuilder image: $IMAGE"
echo "ImageBuilder digest: $BUILDER_DIGEST"
podman run --rm -i \
    --user root \
    -v "$REPO_DIR/shell:/home/build/immortalwrt/shell:ro" \
    -v "$REPO_DIR/x86-64/build25.sh:/home/build/immortalwrt/build.sh:ro" \
    -v "$STAGE/files:/mnt/home-gw-files:ro" \
    -v "$STAGE/local-packages:/mnt/local-packages:ro" \
    -v "$OUT:/mnt/out" \
    -e WORKDIR=/home/build/immortalwrt \
    -e ROOTFS_PARTSIZE="$ROOTFS_SIZE" \
    -e INCLUDE_DOCKER=no \
    -e EXTRA_FILES_DIR=/mnt/home-gw-files \
    -e LOCAL_PACKAGES_DIR=/mnt/local-packages \
    -e OUT_DIR=/mnt/out \
    -e MAKE_MANIFEST=1 \
    -e SOURCE_REVISION="$SOURCE_REVISION" \
    -e SOURCE_DIRTY="$SOURCE_DIRTY" \
    -e IMAGEBUILDER_IMAGE="$IMAGE" \
    -e IMAGEBUILDER_DIGEST="$BUILDER_DIGEST" \
    -e EXPECTED_HOME_GW_SH_SHA256="$EXPECTED_HOME_GW_SH_SHA256" \
    -e EXPECTED_NIKKI_FEED_SH_SHA256="$EXPECTED_NIKKI_FEED_SH_SHA256" \
    "$IMAGE" /bin/bash /home/build/immortalwrt/build.sh

echo "Outputs:"
ls -lh "$OUT"
echo "SHA256:"
cat "$OUT/SHA256SUMS"
