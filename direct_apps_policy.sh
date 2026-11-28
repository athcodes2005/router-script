#!/bin/sh
# Destination policy for VPN-sensitive apps (e.g. Zepto); independent of the WARP lifecycle.
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
[ ! -f "$DIR/.env" ] || . "$DIR/.env"
. "$DIR/defaults.sh"

DIRECT_APPS_TABLE=103
DIRECT_APPS_PRIORITY=720
DIRECT_APPS_MARK=0x200000
DIRECT_APPS_MASK=0x200000
DOMAINS_FILE="$DIR/direct_app_domains.txt"

if [ "$DIRECT_APPS_WAN_POLICY" != "1" ]; then
    if [ "${1:-}" = configure-dns ]; then
        uci delete dhcp.direct_apps 2>/dev/null || true
        for ENTRY in $(uci -q get dhcp.@dnsmasq[0].ipset 2>/dev/null || true); do
            case "$ENTRY" in */direct_app_dns4,direct_app_dns6) uci del_list "dhcp.@dnsmasq[0].ipset=$ENTRY" ;; esac
        done
        exit 0
    fi
    if [ "${1:-}" = check-dns ]; then
        [ -z "$(uci -q get dhcp.direct_apps 2>/dev/null || true)" ] || exit 1
        case " $(uci -q get dhcp.@dnsmasq[0].ipset 2>/dev/null | tr '\n' ' ' || true) " in
            *"/direct_app_dns4,direct_app_dns6 "*) exit 1 ;;
        esac
        exit 0
    fi

    REMOVED=0
    case "$(iptables -t mangle -S PREROUTING 2>/dev/null || true)" in
        *direct_app_dns4*)
            while iptables -t mangle -D PREROUTING -i "$LAN_IF" -m set --match-set direct_app_dns4 dst -j MARK --set-xmark "$DIRECT_APPS_MARK/$DIRECT_APPS_MASK" 2>/dev/null; do
                REMOVED=1
            done
            ;;
    esac
    case "$(ip6tables -S FORWARD 2>/dev/null || true)" in
        *direct_app_dns6*)
            for REJECT in tcp-reset icmp6-port-unreachable; do
                set -- -i "$LAN_IF"
                [ "$REJECT" != tcp-reset ] || set -- "$@" -p tcp
                while ip6tables -D FORWARD "$@" -m set --match-set direct_app_dns6 dst -j REJECT --reject-with "$REJECT" 2>/dev/null; do
                    REMOVED=1
                done
            done
            ;;
    esac
    RULES_NOW="$(ip rule show 2>/dev/null || true)"
    if printf '%s\n' "$RULES_NOW" | grep -Eq "^$DIRECT_APPS_PRIORITY:.*fwmark $DIRECT_APPS_MARK/$DIRECT_APPS_MASK .*lookup $DIRECT_APPS_TABLE"; then
        while ip rule del priority "$DIRECT_APPS_PRIORITY" fwmark "$DIRECT_APPS_MARK/$DIRECT_APPS_MASK" table "$DIRECT_APPS_TABLE" 2>/dev/null; do
            REMOVED=1
        done
    fi
    if [ -n "$(ip route show table "$DIRECT_APPS_TABLE" 2>/dev/null || true)" ]; then
        ip route flush table "$DIRECT_APPS_TABLE" 2>/dev/null || true
        REMOVED=1
    fi
    for SET in direct_app_dns4 direct_app_dns6; do
        if ipset list -n "$SET" >/dev/null 2>&1; then
            ipset destroy "$SET" 2>/dev/null && REMOVED=1 || true
        fi
    done
    if [ "$REMOVED" -eq 1 ]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') - Direct-apps WAN policy disabled; removed active direct-WAN app rules."
    fi
    exit 0
fi

# DNS configuration mode is called before dnsmasq restarts. Create sets first so
# dnsmasq can populate them immediately on startup, and preserve unrelated sets.
for family in 4 6; do
    FAMILY=inet
    [ "$family" -eq 4 ] || FAMILY=inet6
    ipset create "direct_app_dns$family" hash:ip family "$FAMILY" timeout "$DIRECT_APP_IPSET_TIMEOUT" maxelem 4096 -exist
done

if [ "${1:-}" = configure-dns ]; then
    # Clean up any legacy dnsmasq.@dnsmasq[0].ipset entries (ignored on OpenWrt
    # 21.02+/GL.iNet 4.11.0, where /etc/init.d/dnsmasq reads config ipset sections).
    for ENTRY in $(uci -q get dhcp.@dnsmasq[0].ipset 2>/dev/null || true); do
        case "$ENTRY" in */direct_app_dns4,direct_app_dns6) uci del_list "dhcp.@dnsmasq[0].ipset=$ENTRY" ;; esac
    done
    uci delete dhcp.direct_apps 2>/dev/null || true
    uci set dhcp.direct_apps=ipset
    uci add_list dhcp.direct_apps.name='direct_app_dns4'
    uci add_list dhcp.direct_apps.name='direct_app_dns6'
    while IFS= read -r DOMAIN; do
        case "$DOMAIN" in ''|\#*) continue ;; esac
        uci add_list "dhcp.direct_apps.domain=$DOMAIN"
    done < "$DOMAINS_FILE"
    exit 0
fi

if [ "${1:-}" = check-dns ]; then
    [ "$(uci -q get dhcp.direct_apps 2>/dev/null || true)" = "ipset" ] || exit 1
    [ "$(uci -q get dhcp.direct_apps.name 2>/dev/null | tr '\n' ' ' || true)" = "direct_app_dns4 direct_app_dns6 " ] ||
        [ "$(uci -q get dhcp.direct_apps.name 2>/dev/null || true)" = "direct_app_dns4 direct_app_dns6" ] || exit 1
    CURRENT=" $(uci -q get dhcp.direct_apps.domain 2>/dev/null | tr '\n' ' ' || true) "
    awk -v current="$CURRENT" '
        $0 == "" || /^#/ { next }
        { want[$0] = 1 }
        index(current, " " $0 " ") == 0 { bad = 1 }
        END {
            n = split(current, items, " ")
            for (i = 1; i <= n; i++) {
                if (items[i] != "" && !(items[i] in want)) bad = 1
            }
            exit bad
        }
    ' "$DOMAINS_FILE"
    exit 0
fi

GW="$(ip -4 route show default dev "$WAN_IF" | awk '/via/ {print $3; exit}')"
[ -n "$GW" ] || { echo 'Direct-apps WAN policy: WAN gateway missing' >&2; exit 1; }

ip route replace "$LAN_SUBNET" dev "$LAN_IF" table "$DIRECT_APPS_TABLE"
WAN_NET="$(ip -4 route show dev "$WAN_IF" scope link | awk '$1 ~ /\// {print $1; exit}')"
[ -z "$WAN_NET" ] || ip route replace "$WAN_NET" dev "$WAN_IF" table "$DIRECT_APPS_TABLE"
ip route replace default via "$GW" dev "$WAN_IF" table "$DIRECT_APPS_TABLE"

if ! ip rule show | grep -Eq "^$DIRECT_APPS_PRIORITY:.*fwmark $DIRECT_APPS_MARK/$DIRECT_APPS_MASK .*lookup $DIRECT_APPS_TABLE"; then
    ip rule add priority "$DIRECT_APPS_PRIORITY" fwmark "$DIRECT_APPS_MARK/$DIRECT_APPS_MASK" table "$DIRECT_APPS_TABLE"
fi

# Append to PREROUTING (not -I 1) so GAME_SESSION_POLICY stays first; marks use
# independent bit 21 and only apply to LAN-originated traffic (never router probes).
iptables -t mangle -C PREROUTING -i "$LAN_IF" -m set --match-set direct_app_dns4 dst -j MARK --set-xmark "$DIRECT_APPS_MARK/$DIRECT_APPS_MASK" 2>/dev/null ||
    iptables -t mangle -A PREROUTING -i "$LAN_IF" -m set --match-set direct_app_dns4 dst -j MARK --set-xmark "$DIRECT_APPS_MARK/$DIRECT_APPS_MASK"

# No native WAN IPv6: reject LAN IPv6 to matched app hosts above the LAN->tun0
# ACCEPT rule so dual-stack clients fall back immediately to IPv4 over eth0.
if ! ip6tables -S FORWARD 2>/dev/null | awk -v accept="-A FORWARD -i $LAN_IF -o $TUN_IF -j ACCEPT" '
    $0 == accept { exit }
    / --match-set direct_app_dns6 dst -j REJECT / { rejects++ }
    END { exit rejects != 2 }'; then
    for REJECT in tcp-reset icmp6-port-unreachable; do
        set -- -i "$LAN_IF"
        [ "$REJECT" != tcp-reset ] || set -- "$@" -p tcp
        while ip6tables -D FORWARD "$@" -m set --match-set direct_app_dns6 dst -j REJECT --reject-with "$REJECT" 2>/dev/null; do :; done
    done
    ip6tables -I FORWARD 1 -i "$LAN_IF" -m set --match-set direct_app_dns6 dst -j REJECT --reject-with icmp6-port-unreachable
    ip6tables -I FORWARD 1 -i "$LAN_IF" -p tcp -m set --match-set direct_app_dns6 dst -j REJECT --reject-with tcp-reset
    echo "$(date '+%Y-%m-%d %H:%M:%S') - Direct-app IPv6 rejects reinstalled above the LAN to $TUN_IF accept."
fi
