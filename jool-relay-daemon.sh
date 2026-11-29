#!/bin/sh

set -eu

CONFIG_FILE="/etc/jool-relay.conf"

[ -r "$CONFIG_FILE" ] || {
    echo "Missing configuration: $CONFIG_FILE" >&2
    exit 1
}

. "$CONFIG_FILE"

: "${DOMAIN:=}"
: "${NS:=jool-ns}"
: "${INSTANCE:=jool-relay}"
: "${DUMMY_TARGET_V4:=192.0.2.1}"
: "${DUMMY_SOURCE_V4:=192.0.2.2}"
: "${VPS_RELAY_V6:=}"
: "${INTERVAL:=60}"
: "${EXT_IF:=eth0}"
: "${UDP_PORTS:=}"
: "${TCP_PORTS:=}"
: "${DOCKER_INTEGRATION:=auto}"

VETH_HOST="veth-host"
VETH_NS="veth-ns"

CURRENT_IPV6=""

log() {
    logger -t jool-relay "$*"
}

die() {
    log "ERROR: $*"
    exit 1
}

check_ports() {
    for port in $1; do
        case "$port" in
            ''|*[!0-9]*) return 1 ;;
        esac

        [ "$port" -ge 1 ] &&
        [ "$port" -le 65535 ] || return 1
    done
    return 0
}

validate_config() {
    [ -n "$DOMAIN" ] || die "DOMAIN missing"
    [ -n "$VPS_RELAY_V6" ] || die "VPS_RELAY_V6 missing"

    case "$VPS_RELAY_V6" in
        *:*) ;;
        *) die "Invalid VPS_RELAY_V6" ;;
    esac

    case "$INTERVAL" in
        ''|*[!0-9]*) die "Invalid INTERVAL" ;;
    esac

    [ "$INTERVAL" -gt 0 ] || die "INTERVAL must be positive"

    check_ports "$UDP_PORTS" || die "Invalid UDP_PORTS"
    check_ports "$TCP_PORTS" || die "Invalid TCP_PORTS"

    [ -n "$UDP_PORTS$TCP_PORTS" ] ||
        die "No TCP or UDP ports configured"

    command -v nft >/dev/null 2>&1 || die "nft missing"
    command -v ip >/dev/null 2>&1 || die "ip missing"
    command -v dig >/dev/null 2>&1 || die "dig missing"
    command -v jool_siit >/dev/null 2>&1 || die "jool_siit missing"
}

# =========================================
# Docker integration
# =========================================

docker_available() {
    [ "$DOCKER_INTEGRATION" != "no" ] || return 1

    command -v iptables >/dev/null 2>&1 || return 1
    iptables -w -nL DOCKER-USER >/dev/null 2>&1
}

docker_rehook() {
    [ "$DOCKER_INTEGRATION" != "no" ] || return 0

    iptables -w -nL DOCKER-USER >/dev/null 2>&1 || return 0
    iptables -w -nL JOOL-RELAY >/dev/null 2>&1 || return 0

    while iptables -w -C DOCKER-USER \
        -m comment --comment "jool-relay-jump" \
        -j JOOL-RELAY >/dev/null 2>&1; do

        iptables -w -D DOCKER-USER \
            -m comment --comment "jool-relay-jump" \
            -j JOOL-RELAY
    done

    iptables -w -I DOCKER-USER 1 \
        -m comment --comment "jool-relay-jump" \
        -j JOOL-RELAY

    return 0
}

setup_docker_firewall() {
    docker_available || {
        log "Docker integration not active"
        return 0
    }

    iptables -w -N JOOL-RELAY 2>/dev/null ||
        iptables -w -F JOOL-RELAY

    for port in $UDP_PORTS; do
        iptables -w -A JOOL-RELAY \
            -i "$EXT_IF" -o "$VETH_HOST" \
            -p udp --dport "$port" -j ACCEPT

        iptables -w -A JOOL-RELAY \
            -i "$VETH_HOST" -o "$EXT_IF" \
            -p udp --sport "$port" -j ACCEPT
    done

    for port in $TCP_PORTS; do
        iptables -w -A JOOL-RELAY \
            -i "$EXT_IF" -o "$VETH_HOST" \
            -p tcp --dport "$port" -j ACCEPT

        iptables -w -A JOOL-RELAY \
            -i "$VETH_HOST" -o "$EXT_IF" \
            -p tcp --sport "$port" -j ACCEPT
    done

    iptables -w -A JOOL-RELAY -j RETURN

    docker_rehook

    log "Docker integration active"
}

cleanup_docker_firewall() {
    command -v iptables >/dev/null 2>&1 || return 0

    while iptables -w -C DOCKER-USER \
        -m comment --comment "jool-relay-jump" \
        -j JOOL-RELAY >/dev/null 2>&1; do

        iptables -w -D DOCKER-USER \
            -m comment --comment "jool-relay-jump" \
            -j JOOL-RELAY
    done

    iptables -w -F JOOL-RELAY 2>/dev/null || true
    iptables -w -X JOOL-RELAY 2>/dev/null || true
}

# =========================================
# nftables
# =========================================

cleanup_nft_firewall() {

    # Remove our jump from inet filter forward
    if nft list chain inet filter forward >/dev/null 2>&1; then
        while :; do
            handle=$(
                nft -a list chain inet filter forward 2>/dev/null |
                sed -n '/comment "jool-relay-jump"/s/.*# handle //p' |
                head -n 1
            )

            [ -n "$handle" ] || break

            nft delete rule inet filter forward \
                handle "$handle" 2>/dev/null || break
        done
    fi

    # Remove only our own chain
    if nft list chain inet filter JOOL_RELAY >/dev/null 2>&1; then
        nft flush chain inet filter JOOL_RELAY 2>/dev/null || true
        nft delete chain inet filter JOOL_RELAY 2>/dev/null || true
    fi

    # Our dedicated NAT table
    nft delete table ip jool_relay 2>/dev/null || true
}

setup_nft_firewall() {

    nft list chain inet filter forward >/dev/null 2>&1 ||
        die "inet filter forward chain missing"

    # NAT table
    nft add table ip jool_relay

    nft add chain ip jool_relay prerouting \
        '{ type nat hook prerouting priority dstnat; policy accept; }'

    nft add chain ip jool_relay postrouting \
        '{ type nat hook postrouting priority srcnat; policy accept; }'

    # UDP NAT
    for port in $UDP_PORTS; do

        nft add rule ip jool_relay prerouting \
            iifname "$EXT_IF" udp dport "$port" \
            dnat to "$DUMMY_TARGET_V4"

        nft add rule ip jool_relay postrouting \
            ip daddr "$DUMMY_TARGET_V4" udp dport "$port" \
            snat to "$DUMMY_SOURCE_V4"
    done

    # TCP NAT
    for port in $TCP_PORTS; do

        nft add rule ip jool_relay prerouting \
            iifname "$EXT_IF" tcp dport "$port" \
            dnat to "$DUMMY_TARGET_V4"

        nft add rule ip jool_relay postrouting \
            ip daddr "$DUMMY_TARGET_V4" tcp dport "$port" \
            snat to "$DUMMY_SOURCE_V4"
    done

    # Dedicated forwarding chain inside existing inet filter table
    nft add chain inet filter JOOL_RELAY

    for port in $UDP_PORTS; do

        nft add rule inet filter JOOL_RELAY \
            iifname "$EXT_IF" oifname "$VETH_HOST" \
            udp dport "$port" accept

        nft add rule inet filter JOOL_RELAY \
            iifname "$VETH_HOST" oifname "$EXT_IF" \
            udp sport "$port" accept
    done

    for port in $TCP_PORTS; do

        nft add rule inet filter JOOL_RELAY \
            iifname "$EXT_IF" oifname "$VETH_HOST" \
            tcp dport "$port" accept

        nft add rule inet filter JOOL_RELAY \
            iifname "$VETH_HOST" oifname "$EXT_IF" \
            tcp sport "$port" accept
    done

    # Insert before existing firewall rules
    nft insert rule inet filter forward \
        jump JOOL_RELAY comment "jool-relay-jump"

    log "nftables firewall active"
}

# =========================================
# Complete firewall management
# =========================================

cleanup_firewall() {
    cleanup_nft_firewall
    cleanup_docker_firewall
}

setup_firewall() {
    setup_nft_firewall
    setup_docker_firewall
}

# =========================================
# Network namespace
# =========================================

cleanup_namespace() {

    ip -6 neigh del proxy "$VPS_RELAY_V6" \
        dev "$EXT_IF" 2>/dev/null || true

    ip -6 route del "$VPS_RELAY_V6/128" \
        2>/dev/null || true

    ip route del "$DUMMY_TARGET_V4/32" \
        2>/dev/null || true

    ip netns exec "$NS" \
        jool_siit instance remove "$INSTANCE" \
        2>/dev/null || true

    ip netns del "$NS" 2>/dev/null || true

    ip link del "$VETH_HOST" 2>/dev/null || true
}

setup_namespace() {

    ip netns del "$NS" 2>/dev/null || true
    ip link del "$VETH_HOST" 2>/dev/null || true

    ip netns add "$NS" || die "Cannot create namespace"

    ip link add "$VETH_HOST" type veth peer name "$VETH_NS"
    ip link set "$VETH_NS" netns "$NS"

    # Host
    ip link set "$VETH_HOST" up

    ip addr add 169.254.1.1/30 dev "$VETH_HOST"
    ip -6 addr add fd00:dead:beef::1/64 \
        dev "$VETH_HOST" nodad

    ip route replace "$DUMMY_TARGET_V4/32" \
        via 169.254.1.2 dev "$VETH_HOST"

    ip -6 route replace "$VPS_RELAY_V6/128" \
        via fd00:dead:beef::2 dev "$VETH_HOST"

    # Namespace
    ip netns exec "$NS" ip link set lo up
    ip netns exec "$NS" ip link set "$VETH_NS" up

    ip netns exec "$NS" ip addr add 169.254.1.2/30 \
        dev "$VETH_NS"

    ip netns exec "$NS" ip -6 addr add fd00:dead:beef::2/64 \
        dev "$VETH_NS" nodad

    ip netns exec "$NS" ip route replace default \
        via 169.254.1.1 dev "$VETH_NS"

    ip netns exec "$NS" ip -6 route replace default \
        via fd00:dead:beef::1 dev "$VETH_NS"

    # Forwarding
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null
    sysctl -w net.ipv6.conf.all.proxy_ndp=1 >/dev/null

    sysctl -w "net.ipv6.conf.${EXT_IF}.proxy_ndp=1" >/dev/null

    ip netns exec "$NS" \
        sysctl -w net.ipv4.ip_forward=1 >/dev/null

    ip netns exec "$NS" \
        sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null

    # NDP proxy
    ip -6 neigh replace proxy "$VPS_RELAY_V6" \
        dev "$EXT_IF"

    # Jool
    modprobe jool_siit ||
        die "Cannot load jool_siit module"

    ip netns exec "$NS" \
        jool_siit instance add "$INSTANCE" --netfilter ||
        die "Cannot create Jool instance"

    # Fixed source mapping
    ip netns exec "$NS" \
        jool_siit -i "$INSTANCE" eamt add \
        "$DUMMY_SOURCE_V4" "$VPS_RELAY_V6" ||
        die "Cannot create source EAMT mapping"

    log "Namespace and Jool initialized"
}

# =========================================
# DNS and EAMT
# =========================================

resolve_ipv6() {
    dig +short +time=3 +tries=2 AAAA "$DOMAIN" \
        @ns1.dynv6.com |
        grep -E '^[0-9a-fA-F:]+$' |
        head -n 1
}

update_mapping() {

    NEW_IPV6="$1"

    [ -n "$NEW_IPV6" ] || return 1

    if [ -n "$CURRENT_IPV6" ]; then
        ip netns exec "$NS" \
            jool_siit -i "$INSTANCE" eamt remove \
            "$DUMMY_TARGET_V4" "$CURRENT_IPV6" ||
            return 1
    fi

    if ! ip netns exec "$NS" \
        jool_siit -i "$INSTANCE" eamt add \
        "$DUMMY_TARGET_V4" "$NEW_IPV6"; then

        # Restore previous mapping if possible
        if [ -n "$CURRENT_IPV6" ]; then
            ip netns exec "$NS" \
                jool_siit -i "$INSTANCE" eamt add \
                "$DUMMY_TARGET_V4" "$CURRENT_IPV6" || true
        fi

        return 1
    fi

    CURRENT_IPV6="$NEW_IPV6"

    log "Fritzbox IPv6 updated: $CURRENT_IPV6"
}

# =========================================
# Cleanup
# =========================================

cleanup() {
    log "Stopping jool-relay"

    cleanup_firewall
    cleanup_namespace

    log "Cleanup completed"
}

trap cleanup EXIT
trap 'exit 0' TERM INT HUP

# =========================================
# Special command for docker-firewall
# =========================================

if [ "${1:-}" = "--firewall-rehook" ]; then
    docker_rehook
    exit 0
fi

# =========================================
# Main
# =========================================

validate_config

log "Starting jool-relay"

# Remove stale resources from previous run
cleanup_firewall
cleanup_namespace

setup_namespace

# Initial DNS lookup
NEW_IPV6=$(resolve_ipv6 || true)

[ -n "$NEW_IPV6" ] ||
    die "Cannot resolve initial IPv6 for $DOMAIN"

update_mapping "$NEW_IPV6" ||
    die "Initial EAMT mapping failed"

# Only expose ports after Jool is ready
setup_firewall

log "Relay started successfully"

# =========================================
# Monitoring loop
# =========================================

while :; do

    sleep "$INTERVAL" &
    wait $!

    NEW_IPV6=$(resolve_ipv6 || true)

    if [ -z "$NEW_IPV6" ]; then
        log "DNS lookup failed, keeping previous mapping"
        continue
    fi

    if [ "$NEW_IPV6" != "$CURRENT_IPV6" ]; then
        update_mapping "$NEW_IPV6" ||
            log "EAMT update failed, retaining previous mapping"
    fi
done

