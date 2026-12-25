#!/bin/sh
# Safe first-boot service enablement and configuration migration for home-gw.
# Do not modify credentials; provisioning injects those in the maintenance window.

set -e

LOG="/tmp/uci-defaults-home-gw.log"
echo "Starting 99-home-gw.sh at $(date)" >> "$LOG"

PROVISIONED=0
if [ -f /etc/home-gw-provisioned ] && grep -qx 'complete=1' /etc/home-gw-provisioned && \
   [ -f /etc/config/network ] && [ -f /etc/config/tailscale ] && \
   [ -f /etc/tailscale/tailscaled.state ] && [ -f /etc/ddns-go/config.yaml ] && \
   [ -f /etc/natfrp/config.json ]; then
    PROVISIONED=1
elif [ -f /etc/home-gw-provisioned ]; then
    echo "Removing stale provisioning marker with missing credential files" >> "$LOG"
    rm -f /etc/home-gw-provisioned
fi

# Migrate preserved sysupgrade configs from the old dnsmasq port. Avahi owns
# standard UDP 5353; Mosdns owns 53 and dnsmasq is auxiliary on 5354.
if uci -q get dhcp.@dnsmasq[0] >/dev/null 2>&1; then
    dnsmasq_port="$(uci -q get dhcp.@dnsmasq[0].port 2>/dev/null || true)"
    if [ "$dnsmasq_port" = "5353" ]; then
        uci -q set dhcp.@dnsmasq[0].port='5354'
        uci -q commit dhcp
        echo "Migrated dnsmasq port 5353 -> 5354" >> "$LOG"
    fi
fi

# Without a complete provisioning marker, persist WAN disabled as a second
# crash-safety barrier after provisioning aborted or after config restore.
if [ "$PROVISIONED" != "1" ] && uci -q get network.wan >/dev/null 2>&1; then
    uci -q set network.wan.disabled='1'
    uci -q commit network
    echo "WAN disabled until provisioning completes" >> "$LOG"
fi

# The base image ships an empty root password. Lock password login until the
# maintenance-window provisioning sets a real root password/hash. Serial
# console is the guaranteed initial path; SSH pubkey login requires key injection.
if [ -f /etc/shadow ] && awk -F: '$1=="root" && $2=="" {found=1} END{exit !found}' /etc/shadow; then
    sed -i 's/^root::/root:!:/' /etc/shadow
    echo "Locked empty root password until provisioning" >> "$LOG"
fi

# Services which are safe to enable without runtime-injected credentials.
# Matches the legacy home-gw enabled service set on x86-64.
for svc in \
    dropbear \
    dnsmasq \
    mosdns \
    socat \
    luci_socat \
    socat-relay \
    ts-addr-watch \
    miniupnpd \
    nlbwmon \
    samba4 \
    ttyd \
    uhttpd \
    vlmcsd \
    netdata \
    avahi-daemon \
    wsdd2 \
    hd-idle \
    watchcat \
    zram \
    etherwake \
    sysntpd \
    dbus \
    ucitrack \
    sudo
do
    if [ -x "/etc/init.d/$svc" ]; then
        /etc/init.d/"$svc" enable 2>/dev/null || {
            echo "Failed to enable safe service: $svc" >&2
            exit 1
        }
    fi
done

# Do not rely on a mutable upstream package default for the transparent proxy.
# Preserve an enabled Nikki only on an already provisioned/upgraded system.
if [ "$PROVISIONED" != "1" ] && uci -q get nikki.config >/dev/null 2>&1; then
    uci -q set nikki.config.enabled='0'
    uci -q commit nikki
fi

# Credential-bearing services stay disabled until provisioning has injected
# their secrets/state. A completion marker is preserved by sysupgrade: after an
# upgrade, restore the deliberately provisioned service set instead of disabling
# it again when this image's uci-defaults scripts run.
for svc in ddns-go tailscale tailscale-settings natfrp; do
    if [ -x "/etc/init.d/$svc" ]; then
        if [ "$PROVISIONED" = "1" ]; then
            /etc/init.d/"$svc" enable 2>/dev/null || {
                echo "Failed to enable provisioned service: $svc" >&2
                exit 1
            }
        else
            /etc/init.d/"$svc" disable 2>/dev/null || {
                echo "Failed to disable unprovisioned service: $svc" >&2
                exit 1
            }
        fi
    fi
done

# Ensure the wolplus config exists for its LuCI controller guard.
[ -f /etc/config/wolplus ] || touch /etc/config/wolplus

# Merge locally injected private CA certificates into the system trust bundle
# (ca-bundle in 25.12 is a static concatenated file, not a scanned directory).
if [ -f /etc/ssl/certs/ca-certificates.crt ]; then
    for ca in /usr/local/share/ca-certificates/*.cer /usr/local/share/ca-certificates/*.crt; do
        [ -f "$ca" ] || continue
        fp="$(sed -n '2p' "$ca")"
        if [ -n "$fp" ] && ! grep -qF "$fp" /etc/ssl/certs/ca-certificates.crt; then
            printf '\n' >> /etc/ssl/certs/ca-certificates.crt
            cat "$ca" >> /etc/ssl/certs/ca-certificates.crt
            echo "Merged local CA: $ca" >> "$LOG"
        fi
    done
fi

# Note: do not use `rm -f "$0"` here. uci-defaults scripts may be sourced
# from an init script whose $0 is /etc/rc.common; OpenWrt removes scripts
# under /etc/uci-defaults automatically after successful execution.
exit 0
