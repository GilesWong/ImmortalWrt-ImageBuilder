#!/bin/sh
# Provision home-gw runtime secrets/state onto a freshly booted 25.12.2 image.
# Run as root on the target VM with the maintenance-window secrets directory:
#
#   sh provision-home-gw.sh /tmp/home-gw-secrets
#
# Normal operation requires <secrets>/root.hash or ROOT_PASSWORD_HASH (for
# example from `openssl passwd -6`). A deliberate key-only recovery run can set
# ALLOW_LOCKED_ROOT=1, which leaves LuCI/ttyd password login unavailable.
# This script must never be committed with secrets; it only copies files from
# the temporary directory supplied by the operator.

set -eu
umask 077

PROVISION_STARTED=0
PROVISION_COMPLETE=0
TMP_PATHS=""
TS_STAGE=""
TS_BACKUP=""
TS_EXISTED=0
TS_SWITCHED=0
NET_STAGE_DIR=""
WAN_DESIRED_DISABLED=0

service_any_running() {
    ubus call service list "{\"name\":\"$1\"}" 2>/dev/null | \
        jsonfilter -e '@.*.instances.*.running' 2>/dev/null | grep -qx 'true'
}

service_main_running() {
    ubus call service list "{\"name\":\"$1\"}" 2>/dev/null | \
        jsonfilter -e '@.*.instances.main.running' 2>/dev/null | grep -qx 'true'
}

credential_services_inactive() {
    failed=0
    for proc in tailscaled ddns-go natfrp-service natfrp-frpc; do
        if pidof "$proc" >/dev/null 2>&1; then
            echo "Credential process is still running: $proc" >&2
            failed=1
        fi
    done
    for svc in ddns-go tailscale tailscale-settings natfrp; do
        if ! enabled_links="$(find /etc/rc.d -maxdepth 1 -name "S[0-9]*$svc" -print)"; then
            echo "Failed to verify rc.d links for $svc" >&2
            failed=1
        elif [ -n "$enabled_links" ]; then
            echo "Credential service is still enabled: $svc" >&2
            failed=1
        fi
    done
    return "$failed"
}

# The real secrets config must stay untouched. Validate the structures we need
# before any change, then add the reviewed local-SRV forwarding rules to the
# staged copy installed on the target. Only local `_vlmcs._tcp.lan` SRV queries
# go to dnsmasq on loopback 5354; public SRV records stay on the normal DoH path.
mosdns_srv_preflight() {
    cfg="$1"
    yq -e '(.plugins | type) == "!!seq"' "$cfg" >/dev/null || {
        echo "Mosdns config has no plugins list." >&2
        return 1
    }
    yq -e '([.plugins[] | select(.tag == "main_sequence")] | length) == 1 and ([.plugins[] | select(.tag == "main_sequence" and .type == "sequence")] | length) == 1' "$cfg" >/dev/null || {
        echo "Mosdns config must contain exactly one sequence plugin tagged main_sequence." >&2
        return 1
    }
    yq -e '([.plugins[] | select(.tag == "local_srv_domains")] | length) <= 1 and ([.plugins[] | select(.tag == "local_srv_domains" and .type != "domain_set")] | length) == 0' "$cfg" >/dev/null || {
        echo "Mosdns local_srv_domains tag conflicts with an existing non-domain_set plugin." >&2
        return 1
    }
    yq -e '([.plugins[] | select(.tag == "forward_dnsmasq")] | length) <= 1 and ([.plugins[] | select(.tag == "forward_dnsmasq" and .type != "forward")] | length) == 0' "$cfg" >/dev/null || {
        echo "Mosdns forward_dnsmasq tag conflicts with an existing non-forward plugin." >&2
        return 1
    }
    yq -e '([.plugins[] | select(.tag == "forward_dnsmasq") | .args.upstreams[]? | select(.addr != "127.0.0.1:5354")] | length) == 0' "$cfg" >/dev/null || {
        echo "Mosdns forward_dnsmasq already has a different upstream." >&2
        return 1
    }
    main_idx="$(yq -r '.plugins | to_entries | map(select(.value.tag == "main_sequence")) | .[0].key' "$cfg")"
    for tag in local_srv_domains forward_dnsmasq; do
        if [ "$tag" = "local_srv_domains" ]; then
            idx="$(yq -r '.plugins | to_entries | map(select(.value.tag == "local_srv_domains")) | .[0].key // -1' "$cfg")"
        else
            idx="$(yq -r '.plugins | to_entries | map(select(.value.tag == "forward_dnsmasq")) | .[0].key // -1' "$cfg")"
        fi
        if [ "$idx" -ge 0 ] && [ "$idx" -gt "$main_idx" ]; then
            echo "Mosdns plugin $tag must be defined before main_sequence." >&2
            return 1
        fi
    done
}

apply_mosdns_srv_rules() {
    cfg="$1"
    mosdns_srv_preflight "$cfg" || return 1
    yq -i '
        (.plugins[] | select(.tag == "local_srv_domains")) |= (
          .args = ((.args // {}) |
            if ([.exps[]? | select(. == "full:_vlmcs._tcp.lan")] | length) == 0 then
              .exps = ((.exps // []) + ["full:_vlmcs._tcp.lan"])
            else . end
          )
        ) |
        (.plugins[] | select(.tag == "forward_dnsmasq")) |= (
          .args = ((.args // {}) |
            if ([.upstreams[]? | select(.addr == "127.0.0.1:5354")] | length) == 0 then
              .upstreams = ((.upstreams // []) + [{"addr": "127.0.0.1:5354"}])
            else . end
          )
        ) |
        .plugins |= (
          . as $p |
          ($p | map(select(.tag == "local_srv_domains")) | length) as $hl |
          ($p | map(select(.tag == "forward_dnsmasq")) | length) as $hf |
          ($p | to_entries | map(select(.value.tag == "main_sequence")) | .[0].key) as $idx |
          $p[:$idx] +
          (if $hl == 0 then [{"tag": "local_srv_domains", "type": "domain_set", "args": {"exps": ["full:_vlmcs._tcp.lan"]}}] else [] end) +
          (if $hf == 0 then [{"tag": "forward_dnsmasq", "type": "forward", "args": {"upstreams": [{"addr": "127.0.0.1:5354"}]}}] else [] end) +
          $p[$idx:]
        )
    ' "$cfg" || return 1
    yq -i '
        (.plugins[] | select(.tag == "main_sequence") | .args) |= (
          .[] as $item ireduce ({"items": [], "skip": false};
            if .skip then
              .skip = false |
              if (($item | type) == "!!map") and ($item.exec == "accept") and ((($item.matches // []) | tostring) | test("has_resp")) then
                .
              else
                .items += [$item]
              end
            elif (($item | type) == "!!map") and ($item.exec == "$forward_dnsmasq") and (((($item.matches // []) | map(select(. == "qtype 33" or . == "qname $local_srv_domains")) | length) == 2)) then
              .skip = true
            else
              .items += [$item]
            end
          ) | .items |
          [ {"matches": ["qtype 33", "qname $local_srv_domains"], "exec": "$forward_dnsmasq"},
            {"matches": "has_resp", "exec": "accept"} ] + .
        )
    ' "$cfg" || return 1
    yq -e '.' "$cfg" >/dev/null || return 1
    yq -e '
        ([.plugins[] | select(.tag == "local_srv_domains" and .type == "domain_set") | .args.exps[] | select(. == "full:_vlmcs._tcp.lan")] | length) >= 1 and
        ([.plugins[] | select(.tag == "forward_dnsmasq" and .type == "forward") | .args.upstreams[] | select(.addr == "127.0.0.1:5354")] | length) >= 1 and
        ([.plugins[] | select(.tag == "main_sequence") | .args[0] | select(.exec == "$forward_dnsmasq") | .matches[] | select(. == "qtype 33")] | length) == 1 and
        ([.plugins[] | select(.tag == "main_sequence") | .args[0] | select(.exec == "$forward_dnsmasq") | .matches[] | select(. == "qname $local_srv_domains")] | length) == 1 and
        ([.plugins[] | select(.tag == "main_sequence") | .args[1] | select(.exec == "accept") | .matches] | length) == 1
    ' "$cfg" >/dev/null
}

cleanup() {
    rc=$?
    trap - EXIT HUP INT TERM

    # Any incomplete run fails closed: production identities must not start on
    # this boot or the next one. Verify the result instead of trusting stop/disable.
    if [ "$PROVISION_STARTED" = "1" ] && [ "$PROVISION_COMPLETE" != "1" ]; then
        echo "Provisioning incomplete; disabling WAN and credential services." >&2
        rm -f /etc/home-gw-provisioned || rc=1
        if uci -q show network.wan >/dev/null 2>&1; then
            uci -q set network.wan.disabled='1' || rc=1
            uci -q commit network || rc=1
            /etc/init.d/network reload >/dev/null 2>&1 || rc=1
            sleep 2
            wan_state="$(ifstatus wan 2>/dev/null || true)"
            if printf '%s\n' "$wan_state" | grep -q '"up": true' || \
               pidof pppd >/dev/null 2>&1; then
                ifdown wan >/dev/null 2>&1 || rc=1
                sleep 2
                wan_state="$(ifstatus wan 2>/dev/null || true)"
                if printf '%s\n' "$wan_state" | grep -q '"up": true' || \
                   pidof pppd >/dev/null 2>&1; then
                    echo "WAN is still up after fail-closed teardown." >&2
                    rc=1
                fi
            fi
        fi
        for svc in ddns-go tailscale tailscale-settings natfrp; do
            /etc/init.d/"$svc" stop >/dev/null 2>&1 || rc=1
            /etc/init.d/"$svc" disable >/dev/null 2>&1 || rc=1
        done
        credential_services_inactive || rc=1
        if [ -n "$TS_BACKUP" ] && [ -d "$TS_BACKUP" ]; then
            rm -rf /etc/tailscale || rc=1
            mv "$TS_BACKUP" /etc/tailscale || rc=1
        elif [ "$TS_EXISTED" = "0" ] && [ "$TS_SWITCHED" = "1" ]; then
            rm -rf /etc/tailscale || rc=1
        fi
        if [ -e /etc/home-gw-provisioned ]; then
            echo "Failed to remove stale provisioning marker." >&2
            rc=1
        fi
    elif [ -n "$TS_BACKUP" ] && [ -d "$TS_BACKUP" ]; then
        rm -rf "$TS_BACKUP" || rc=1
    fi

    if [ -n "$TS_STAGE" ] && [ -d "$TS_STAGE" ]; then
        rm -rf "$TS_STAGE" || rc=1
    fi
    if [ -n "$NET_STAGE_DIR" ] && [ -d "$NET_STAGE_DIR" ]; then
        rm -rf "$NET_STAGE_DIR" || rc=1
    fi
    for tmp in $TMP_PATHS; do
        rm -f "$tmp" || rc=1
    done
    if [ "$rc" -eq 0 ]; then
        exit 0
    fi
    exit 1
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

SECRETS="${1:-}"
[ -n "$SECRETS" ] && [ -d "$SECRETS" ] || {
    echo "Usage: $0 /path/to/home-gw-secrets" >&2
    exit 1
}
[ "$(id -u)" = "0" ] || {
    echo "Run as root" >&2
    exit 1
}

echo "[1/8] Preflight inputs, tools and services (no changes yet)"
for req in network tailscale/config tailscale/state/tailscaled.state \
           ddns-go/config.yaml mosdns/config mosdns/config_custom.yaml \
           natfrp/config.json uhttpd.crt uhttpd.key \
           dropbear/authorized_keys dropbear/dropbear_ed25519_host_key; do
    [ -f "$SECRETS/$req" ] || {
        echo "Missing required secret file: $SECRETS/$req" >&2
        exit 1
    }
done
[ -d "$SECRETS/tailscale/state" ] || {
    echo "Missing tailscale state directory" >&2
    exit 1
}

for cmd in awk cat chmod chown cp date dropbearkey find fw4 grep head id ifdown \
           ifstatus jsonfilter mkdir mktemp mv openssl pidof rm sha256sum sleep \
           tailscale tailscaled ubus uci yq; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "Missing required command: $cmd" >&2
        exit 1
    }
done
for svc in network firewall mosdns dnsmasq uhttpd dropbear \
           ddns-go tailscale tailscale-settings natfrp; do
    [ -x "/etc/init.d/$svc" ] || {
        echo "Missing required init service: $svc" >&2
        exit 1
    }
done
id ddns-go >/dev/null 2>&1 || {
    echo "ddns-go user missing; is the ddns-go package installed?" >&2
    exit 1
}
[ -x /usr/bin/natfrp-service ] && [ -x /usr/bin/natfrp-frpc ] || {
    echo "Missing natfrp service binaries." >&2
    exit 1
}
uci -q get ddns-go.config >/dev/null && uci -q get natfrp.main >/dev/null || {
    echo "Missing ddns-go.config or natfrp.main UCI section." >&2
    exit 1
}

ROOT_HASH="${ROOT_PASSWORD_HASH:-}"
if [ -z "$ROOT_HASH" ] && [ -f "$SECRETS/root.hash" ]; then
    ROOT_HASH="$(cat "$SECRETS/root.hash")"
fi
if [ -z "$ROOT_HASH" ] && [ "${ALLOW_LOCKED_ROOT:-0}" != "1" ]; then
    echo "Missing root.hash/ROOT_PASSWORD_HASH; refusing to provision." >&2
    echo "Set ALLOW_LOCKED_ROOT=1 only for a deliberate key-only recovery run." >&2
    exit 1
fi
if [ -n "$ROOT_HASH" ]; then
    case "$ROOT_HASH" in
        *:*|*'
'*)
            echo "Invalid root password hash format." >&2
            exit 1
            ;;
    esac
    # Normal provisioning uses an unlocked SHA-512 crypt hash from openssl
    # passwd -6. Reject lock prefixes, arbitrary strings and weaker formats.
    if ! printf '%s\n' "$ROOT_HASH" | \
         grep -Eq '^\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$'; then
        echo "root hash must be a valid, unlocked SHA-512 crypt hash (\$6\$)." >&2
        exit 1
    fi
else
    echo "WARNING: ALLOW_LOCKED_ROOT=1; LuCI/ttyd password login remains locked."
fi

# Parse configuration and credentials without printing their contents.
uci -q -c "$SECRETS" show network >/dev/null || {
    echo "Invalid UCI network config." >&2
    exit 1
}
WAN_DESIRED_DISABLED="$(uci -q -c "$SECRETS" get network.wan.disabled 2>/dev/null || true)"
[ -n "$WAN_DESIRED_DISABLED" ] || WAN_DESIRED_DISABLED=0
case "$WAN_DESIRED_DISABLED" in
    0|1) ;;
    *) echo "Invalid network.wan.disabled value in secrets." >&2; exit 1 ;;
esac
uci -q -c "$SECRETS/tailscale" show config >/dev/null || {
    echo "Invalid UCI tailscale config." >&2
    exit 1
}
uci -q -c "$SECRETS/mosdns" show config >/dev/null || {
    echo "Invalid UCI mosdns config." >&2
    exit 1
}
yq -e '.' "$SECRETS/ddns-go/config.yaml" >/dev/null || {
    echo "Invalid ddns-go YAML." >&2
    exit 1
}
yq -e '.' "$SECRETS/mosdns/config_custom.yaml" >/dev/null || {
    echo "Invalid mosdns YAML." >&2
    exit 1
}
mosdns_srv_preflight "$SECRETS/mosdns/config_custom.yaml" || exit 1
jsonfilter -i "$SECRETS/natfrp/config.json" -e '@' >/dev/null || {
    echo "Invalid natfrp JSON." >&2
    exit 1
}
openssl x509 -in "$SECRETS/uhttpd.crt" -noout >/dev/null
openssl pkey -in "$SECRETS/uhttpd.key" -noout >/dev/null
cert_pub="$(openssl x509 -in "$SECRETS/uhttpd.crt" -pubkey -noout | \
    openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
key_pub="$(openssl pkey -in "$SECRETS/uhttpd.key" -pubout -outform DER 2>/dev/null | \
    sha256sum | awk '{print $1}')"
[ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ] || {
    echo "uhttpd certificate and private key do not match." >&2
    exit 1
}
if [ -f "$SECRETS/natfrp/webui.crt" ] || [ -f "$SECRETS/natfrp/webui.key" ]; then
    [ -f "$SECRETS/natfrp/webui.crt" ] && [ -f "$SECRETS/natfrp/webui.key" ] || {
        echo "natfrp webui.crt and webui.key must be supplied as a pair." >&2
        exit 1
    }
    openssl x509 -in "$SECRETS/natfrp/webui.crt" -noout >/dev/null
    openssl pkey -in "$SECRETS/natfrp/webui.key" -noout >/dev/null
    cert_pub="$(openssl x509 -in "$SECRETS/natfrp/webui.crt" -pubkey -noout | \
        openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
    key_pub="$(openssl pkey -in "$SECRETS/natfrp/webui.key" -pubout -outform DER 2>/dev/null | \
        sha256sum | awk '{print $1}')"
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ] || {
        echo "natfrp WebUI certificate and private key do not match." >&2
        exit 1
    }
fi
grep -Eq 'ecdsa-sha2-nistp384|ssh-ed25519|ssh-rsa' \
    "$SECRETS/dropbear/authorized_keys" || {
    echo "No supported public key found in authorized_keys." >&2
    exit 1
}
dropbearkey -y -f "$SECRETS/dropbear/dropbear_ed25519_host_key" >/dev/null
if [ -f "$SECRETS/dropbear/dropbear_rsa_host_key" ]; then
    dropbearkey -y -f "$SECRETS/dropbear/dropbear_rsa_host_key" >/dev/null
fi
fw4 check >/dev/null

install_600() {
    src="$1"
    dst="$2"
    dir="${dst%/*}"
    mkdir -p "$dir"
    tmp="$(mktemp "$dir/.${dst##*/}.tmp.XXXXXX")"
    TMP_PATHS="$TMP_PATHS $tmp"
    cp "$src" "$tmp"
    chmod 600 "$tmp"
    chown root:root "$tmp"
    mv "$tmp" "$dst"
}

echo "[2/8] Invalidate old marker and stop credential-bearing services"
PROVISION_STARTED=1
rm -f /etc/home-gw-provisioned
# Recover from a previous SIGKILL/power-loss: discard staged copies and either
# restore the only surviving Tailscale state backup or remove obsolete backups.
for stale in /etc/.network.provision.* /etc/.tailscale.new.*; do
    [ -e "$stale" ] || continue
    rm -rf "$stale"
done
for old in /etc/.tailscale.old.*; do
    [ -d "$old" ] || continue
    if [ ! -d /etc/tailscale ]; then
        mv "$old" /etc/tailscale
    else
        rm -rf "$old"
    fi
done
for svc in ddns-go tailscale tailscale-settings natfrp; do
    /etc/init.d/"$svc" stop >/dev/null 2>&1
    /etc/init.d/"$svc" disable >/dev/null 2>&1
done
credential_services_inactive || {
    echo "Could not verify stopped/disabled credential services; aborting." >&2
    exit 1
}

echo "[3/8] Install crash-safe network / tailscale / ddns-go / natfrp / mosdns configs"
# Persist WAN disabled in the network file itself before it can be activated.
# This remains safe even if the script is SIGKILLed or power is lost.
NET_STAGE_DIR="$(mktemp -d /etc/.network.provision.XXXXXX)"
cp "$SECRETS/network" "$NET_STAGE_DIR/network"
chmod 600 "$NET_STAGE_DIR/network"
uci -q -c "$NET_STAGE_DIR" set network.wan.disabled='1'
uci -q -c "$NET_STAGE_DIR" commit network
install_600 "$NET_STAGE_DIR/network" /etc/config/network
install_600 "$SECRETS/tailscale/config" /etc/config/tailscale

# Stage and validate the whole Tailscale state directory, then switch it with
# atomic renames. The cleanup trap restores the previous directory on failure.
TS_STAGE="$(mktemp -d /etc/.tailscale.new.XXXXXX)"
TS_BACKUP_BASE="$(mktemp -d /etc/.tailscale.old.XXXXXX)"
rmdir "$TS_BACKUP_BASE"
TS_BACKUP="$TS_BACKUP_BASE"
chmod 700 "$TS_STAGE"
cp -a "$SECRETS/tailscale/state/." "$TS_STAGE/"
find "$TS_STAGE" -exec chown root:root {} +
find "$TS_STAGE" -type f -exec chmod 600 {} +
find "$TS_STAGE" -type d -exec chmod 700 {} +
[ -f "$TS_STAGE/tailscaled.state" ]
if [ -d /etc/tailscale ]; then
    TS_EXISTED=1
    mv /etc/tailscale "$TS_BACKUP"
fi
mv "$TS_STAGE" /etc/tailscale
TS_SWITCHED=1
TS_STAGE=""

mkdir -p /etc/ddns-go
install_600 "$SECRETS/ddns-go/config.yaml" /etc/ddns-go/config.yaml
chown ddns-go:ddns-go /etc/ddns-go /etc/ddns-go/config.yaml
chmod 700 /etc/ddns-go

mkdir -p /etc/natfrp
chmod 700 /etc/natfrp
install_600 "$SECRETS/natfrp/config.json" /etc/natfrp/config.json
for f in webui.crt webui.key; do
    if [ -f "$SECRETS/natfrp/$f" ]; then
        install_600 "$SECRETS/natfrp/$f" "/etc/natfrp/$f"
    fi
done

install_600 "$SECRETS/mosdns/config" /etc/config/mosdns
mkdir -p /etc/mosdns
mosdns_tmp="$(mktemp /etc/mosdns/.config_custom.yaml.tmp.XXXXXX)"
TMP_PATHS="$TMP_PATHS $mosdns_tmp"
cp "$SECRETS/mosdns/config_custom.yaml" "$mosdns_tmp"
chmod 600 "$mosdns_tmp"
chown root:root "$mosdns_tmp"
apply_mosdns_srv_rules "$mosdns_tmp" || {
    echo "Failed to apply mosdns local SRV forwarding rules." >&2
    exit 1
}
mv "$mosdns_tmp" /etc/mosdns/config_custom.yaml

echo "[4/8] Install dropbear keys and uhttpd certificate"
mkdir -p /etc/dropbear
chmod 700 /etc/dropbear
install_600 "$SECRETS/dropbear/authorized_keys" /etc/dropbear/authorized_keys
for f in dropbear_ed25519_host_key dropbear_rsa_host_key; do
    if [ -f "$SECRETS/dropbear/$f" ]; then
        install_600 "$SECRETS/dropbear/$f" "/etc/dropbear/$f"
    fi
done
install_600 "$SECRETS/uhttpd.crt" /etc/uhttpd.crt
install_600 "$SECRETS/uhttpd.key" /etc/uhttpd.key

echo "[5/8] Set root password and commit UCI state"
if [ -n "$ROOT_HASH" ]; then
    shadow_tmp="$(mktemp /etc/.shadow.tmp.XXXXXX)"
    TMP_PATHS="$TMP_PATHS $shadow_tmp"
    awk -v h="$ROOT_HASH" '
        BEGIN {FS=OFS=":"; count=0}
        $1 == "root" {$2=h; count++}
        {print}
        END {if (count != 1) exit 1}
    ' /etc/shadow > "$shadow_tmp"
    chmod 600 "$shadow_tmp"
    chown root:root "$shadow_tmp"
    mv "$shadow_tmp" /etc/shadow
fi
uci -q set ddns-go.config.enabled='1'
uci -q commit ddns-go
uci -q set natfrp.main.enabled='1'
uci -q commit natfrp
# tailscale/config copy already carries the desired service_enabled value.
chmod 600 /etc/config/network /etc/config/tailscale /etc/config/ddns-go /etc/config/natfrp

echo "[6/8] Validate firewall, reload network and restart base services"
# Check before applying the new network state; all later failures also fail closed.
fw4 check >/dev/null
/etc/init.d/network reload
sleep 3
/etc/init.d/firewall reload
fw4 check >/dev/null
/etc/init.d/mosdns restart
/etc/init.d/dnsmasq restart
/etc/init.d/uhttpd restart
# Provision over serial where possible. Restarting dropbear activates injected
# host keys now rather than presenting first-boot keys until the next reboot.
/etc/init.d/dropbear restart
sleep 2
for svc in mosdns dnsmasq uhttpd dropbear; do
    service_any_running "$svc" || {
        echo "Base service has no running procd instance: $svc" >&2
        exit 1
    }
done

echo "[7/8] Start and verify credential services (startup links still disabled)"
# Start transiently for checks without writing rc.d links. A crash before the
# final marker leaves services disabled on the next boot and WAN persisted off.
/etc/init.d/tailscale start
sleep 3
/etc/init.d/tailscale-settings start
/etc/init.d/ddns-go start
/etc/init.d/natfrp start
sleep 2
for svc in tailscale ddns-go; do
    service_any_running "$svc" || {
        echo "Credential service has no running procd instance: $svc" >&2
        exit 1
    }
done
service_main_running natfrp || {
    echo "natfrp main instance is not running; refusing to report success." >&2
    exit 1
}

# tailscale-settings is a one-shot configuration service, so procd status cannot
# prove that `tailscale set` worked. Compare live prefs with the requested UCI.
TAILSCALE_PREFS="$(tailscale debug prefs 2>/dev/null)" || {
    echo "Cannot read live Tailscale prefs." >&2
    exit 1
}
for pair in accept_routes:RouteAll exit_node_allow_lan_access:ExitNodeAllowLANAccess \
            runwebclient:RunWebClient ssh:RunSSH shields_up:ShieldsUp; do
    uci_key="${pair%%:*}"
    pref_key="${pair#*:}"
    expected="$(uci -q get "tailscale.settings.$uci_key" 2>/dev/null || true)"
    [ -n "$expected" ] || continue
    case "$expected" in
        1) expected=true ;;
        0) expected=false ;;
        *) echo "Invalid boolean UCI value for tailscale.$uci_key" >&2; exit 1 ;;
    esac
    actual="$(printf '%s\n' "$TAILSCALE_PREFS" | jsonfilter -e "@.$pref_key")"
    [ "$actual" = "$expected" ] || {
        echo "Tailscale setting not applied: $uci_key" >&2
        exit 1
    }
done
if [ "$(uci -q get tailscale.settings.dns_mode 2>/dev/null || true)" = "magicdns" ]; then
    [ "$(printf '%s\n' "$TAILSCALE_PREFS" | jsonfilter -e '@.CorpDNS')" = "true" ] || {
        echo "Tailscale MagicDNS was not applied." >&2
        exit 1
    }
fi
nosnat="$(uci -q get tailscale.settings.nosnat 2>/dev/null || true)"
case "$nosnat" in
    0) expected=false ;;
    1) expected=true ;;
    *) echo "Invalid tailscale nosnat value." >&2; exit 1 ;;
esac
[ "$(printf '%s\n' "$TAILSCALE_PREFS" | jsonfilter -e '@.NoSNAT')" = "$expected" ] || {
    echo "Tailscale NoSNAT setting was not applied." >&2
    exit 1
}
for route in $(uci -q get tailscale.settings.advertise_routes 2>/dev/null || true); do
    printf '%s\n' "$TAILSCALE_PREFS" | jsonfilter -e '@.AdvertiseRoutes[*]' | \
        grep -qxF "$route" || {
        echo "Tailscale advertised route not applied: $route" >&2
        exit 1
    }
done
fw4 check >/dev/null

# This marker tells post-sysupgrade first-boot logic that credential services
# were deliberately provisioned. It is created only after every hard check.
marker_tmp="$(mktemp /etc/.home-gw-provisioned.tmp.XXXXXX)"
TMP_PATHS="$TMP_PATHS $marker_tmp"
{
    echo 'complete=1'
    echo "provisioned_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
} > "$marker_tmp"
chmod 600 "$marker_tmp"
mv "$marker_tmp" /etc/home-gw-provisioned

# Persist startup links only after every credential/service/DNS/prefs check.
for svc in tailscale tailscale-settings ddns-go natfrp; do
    /etc/init.d/"$svc" enable
done

# WAN is enabled last. Until this point the installed network config itself has
# wan.disabled=1, so SIGKILL or power loss cannot result in unprotected dialing.
if [ "$WAN_DESIRED_DISABLED" = "0" ]; then
    uci -q delete network.wan.disabled
    uci -q commit network
    /etc/init.d/network reload
    sleep 3
    fw4 check >/dev/null
else
    echo "WAN remains disabled as requested by secrets network config."
fi
PROVISION_COMPLETE=1

echo "[8/8] Final status"
for svc in dropbear dnsmasq mosdns tailscale tailscale-settings ddns-go natfrp; do
    printf '%-20s ' "$svc"
    /etc/init.d/"$svc" status 2>/dev/null | head -n1 || true
    echo
done
echo "Provisioning done. Delete the temporary secrets copy and clear shell history."
