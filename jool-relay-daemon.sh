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

NFT_FRAGMENT="/etc/nftables.d/jool-relay.nft"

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
# Docker integration - verify whitelist only
# =========================================

docker_available() {
    [ "$DOCKER_INTEGRATION" != "no" ] || return 1

    command -v docker >/dev/null 2>&1 || return 1
    docker info >/dev/null 2>&1 || return 1
}

docker_check_whitelist() {
    if ! docker_available; then
        if [ "$DOCKER_INTEGRATION" = "yes" ]; then
            log "WARNING: Docker integration enabled but Docker not running"
        else
            log "Docker not running, skipping whitelist check"
        fi
        return 0
    fi

    DOCKER_CONF="/etc/conf.d/docker-firewall"
    [ -r "$DOCKER_CONF" ] || {
        log "WARNING: Docker firewall config not found at $DOCKER_CONF"
        return 0
    }

    . "$DOCKER_CONF"

    # Build list of relay ports
    relay_ports=""
    for port in $TCP_PORTS; do
        relay_ports="$relay_ports $port"
    done
    for port in $UDP_PORTS; do
        relay_ports="$relay_ports $port"
    done

    missing_ports=""
    for port in $relay_ports; do
        found=0
        case ",$ALLOWED_TCP_PORTS," in
            *",$port,"*) found=1 ;;
        esac
        case ",$ALLOWED_UDP_PORTS," in
            *",$port,"*) found=1 ;;
        esac
        [ $found -eq 0 ] && missing_ports="$missing_ports $port"
    done

    if [ -n "$missing_ports" ]; then
        log "WARNING: Relay ports not whitelisted in docker-firewall:$missing_ports"
        log "Add them to ALLOWED_TCP_PORTS / ALLOWED_UDP_PORTS in $DOCKER_CONF"
        log "Then restart docker-firewall: rc-service docker-firewall restart"
    else
        log "Docker firewall whitelist verified for relay ports"
    fi
}

# =========================================
# nftables - fragment-based integration
# =========================================

write_nft_fragment() {
    cat > "$NFT_FRAGMENT" <<EOF
#!/usr/sbin/nft -f
# jool-relay forwarding rules - managed by jool-relay service
# DO NOT EDIT MANUALLY - changes will be overwritten

table inet filter {
    chain jool_relay_fwd {
        # Allow established/related return traffic (reply packets use dynamic ports)
        ct state established,related accept

        # Inbound IPv4: EXT_IF -> veth-host (DNAT'd traffic to Jool namespace)
EOF

    for port in $UDP_PORTS; do
        cat >> "$NFT_FRAGMENT" <<EOF
        iifname "$EXT_IF" oifname "$VETH_HOST" udp dport $port accept
EOF
    done

    for port in $TCP_PORTS; do
        cat >> "$NFT_FRAGMENT" <<EOF
        iifname "$EXT_IF" oifname "$VETH_HOST" tcp dport $port accept
EOF
    done

    cat >> "$NFT_FRAGMENT" <<EOF

        # Outbound IPv4: veth-host -> EXT_IF (SNAT'd return traffic from Jool)
EOF

    for port in $UDP_PORTS; do
        cat >> "$NFT_FRAGMENT" <<EOF
        iifname "$VETH_HOST" oifname "$EXT_IF" udp sport $port accept
EOF
    done

    for port in $TCP_PORTS; do
        cat >> "$NFT_FRAGMENT" <<EOF
        iifname "$VETH_HOST" oifname "$EXT_IF" tcp sport $port accept
EOF
    done

    cat >> "$NFT_FRAGMENT" <<EOF

        # Inbound IPv6: EXT_IF -> veth-host (return traffic to relay's IPv6)
        iifname "$EXT_IF" oifname "$VETH_HOST" ip6 daddr $VPS_RELAY_V6 accept

        # Outbound IPv6: veth-host -> EXT_IF (outbound from relay's IPv6)
        iifname "$VETH_HOST" oifname "$EXT_IF" ip6 saddr $VPS_RELAY_V6 accept
    }

    chain forward {
        jump jool_relay_fwd comment "jool-relay-fwd"
    }
}
EOF
}

remove_nft_fragment() {
    rm -f "$NFT_FRAGMENT"
}

reload_nftables() {
    nft -f /etc/nftables.nft 2>/dev/null || {
        log "WARNING: nftables reload failed, rules may not be active"
        return 1
    }
    return 0
}

cleanup_nft_firewall() {
    log "Cleaning up nftables firewall"

    # Remove our fragment
    remove_nft_fragment

    # Reload nftables to remove the jump and chain
    reload_nftables

    # Our dedicated NAT table (always safe to remove)
    nft delete table ip jool_relay 2>/dev/null || true

    log "nftables firewall cleaned up"
}

setup_nft_firewall() {
    log "Setting up nftables firewall"

    # Ensure inet filter forward chain exists
    nft list chain inet filter forward >/dev/null 2>&1 ||
        die "inet filter forward chain missing"

    # Get EXT_IF public IPv4 for DNAT matching (more reliable than iifname)
    EXT_IF_IP=$(ip -4 addr show "$EXT_IF" scope global 2>/dev/null |
        awk '/inet / {print $2}' | cut -d/ -f1 | head -1)
    if [ -z "$EXT_IF_IP" ]; then
        log "WARNING: Could not determine EXT_IF IPv4, DNAT will match on port only"
        EXT_IF_MATCH=""
    else
        EXT_IF_MATCH="ip daddr $EXT_IF_IP"
        log "DNAT will match on EXT_IF IP: $EXT_IF_IP"
    fi

    # NAT table for DNAT/SNAT
    nft add table ip jool_relay 2>/dev/null || true

    nft add chain ip jool_relay prerouting \
        '{ type nat hook prerouting priority -150; policy accept; }' 2>/dev/null || true

    nft add chain ip jool_relay postrouting \
        '{ type nat hook postrouting priority 150; policy accept; }' 2>/dev/null || true

    # Flush existing NAT rules (idempotent)
    nft flush chain ip jool_relay prerouting 2>/dev/null || true
    nft flush chain ip jool_relay postrouting 2>/dev/null || true

    # UDP NAT
    for port in $UDP_PORTS; do
        if [ -n "$EXT_IF_MATCH" ]; then
            nft add rule ip jool_relay prerouting \
                $EXT_IF_MATCH udp dport "$port" \
                dnat to "$DUMMY_TARGET_V4"
        else
            nft add rule ip jool_relay prerouting \
                udp dport "$port" \
                dnat to "$DUMMY_TARGET_V4"
        fi

        nft add rule ip jool_relay postrouting \
            ip daddr "$DUMMY_TARGET_V4" udp dport "$port" \
            snat to "$DUMMY_SOURCE_V4"
    done

    # TCP NAT
    for port in $TCP_PORTS; do
        if [ -n "$EXT_IF_MATCH" ]; then
            nft add rule ip jool_relay prerouting \
                $EXT_IF_MATCH tcp dport "$port" \
                dnat to "$DUMMY_TARGET_V4"
        else
            nft add rule ip jool_relay prerouting \
                tcp dport "$port" \
                dnat to "$DUMMY_TARGET_V4"
        fi

        nft add rule ip jool_relay postrouting \
            ip daddr "$DUMMY_TARGET_V4" tcp dport "$port" \
            snat to "$DUMMY_SOURCE_V4"
    done

    # Write forwarding fragment
    write_nft_fragment

    # Reload nftables to apply fragment
    reload_nftables || die "Failed to reload nftables"

    log "nftables firewall active"
}

# =========================================
# iptables/ip6tables Docker integration
# Allow relay traffic through Docker's FORWARD chain
# =========================================

setup_iptables_firewall() {
    # Only needed when Docker is running (DOCKER-USER chain exists)
    iptables -L DOCKER-USER -n >/dev/null 2>&1 || {
        log "DOCKER-USER chain not found (Docker not running?), skipping iptables rules"
        return 0
    }

    log "Setting up iptables relay rules in DOCKER-USER"

    # IPv4: accept relay traffic between EXT_IF and VETH_HOST
    # (veth-host is dedicated to relay, so all traffic is relay traffic)
    iptables -I DOCKER-USER 1 -i "$EXT_IF" -o "$VETH_HOST" \
        -j ACCEPT -m comment --comment "jool-relay" 2>/dev/null || true
    iptables -I DOCKER-USER 1 -i "$VETH_HOST" -o "$EXT_IF" \
        -j ACCEPT -m comment --comment "jool-relay" 2>/dev/null || true

    # IPv6: accept relay traffic between EXT_IF and VETH_HOST
    if ip6tables -L DOCKER-USER -n >/dev/null 2>&1; then
        ip6tables -I DOCKER-USER 1 -i "$EXT_IF" -o "$VETH_HOST" \
            -j ACCEPT -m comment --comment "jool-relay" 2>/dev/null || true
        ip6tables -I DOCKER-USER 1 -i "$VETH_HOST" -o "$EXT_IF" \
            -j ACCEPT -m comment --comment "jool-relay" 2>/dev/null || true
    fi

    log "iptables relay rules active"
}

cleanup_iptables_firewall() {
    log "Cleaning up iptables relay rules"

    # Remove our rules from DOCKER-USER (IPv4)
    # Delete by comment to only remove our rules
    iptables -L DOCKER-USER -n --line-numbers 2>/dev/null | \
        grep "jool-relay" | awk '{print $1}' | sort -rn | \
        while read -r num; do
            iptables -D DOCKER-USER "$num" 2>/dev/null || true
        done

    # Remove our rules from DOCKER-USER (IPv6)
    if ip6tables -L DOCKER-USER -n >/dev/null 2>&1; then
        ip6tables -L DOCKER-USER -n --line-numbers 2>/dev/null | \
            grep "jool-relay" | awk '{print $1}' | sort -rn | \
            while read -r num; do
                ip6tables -D DOCKER-USER "$num" 2>/dev/null || true
            done
    fi

    log "iptables relay rules cleaned up"
}

# =========================================
# Complete firewall management
# =========================================

cleanup_firewall() {
    cleanup_iptables_firewall
    cleanup_nft_firewall
}

setup_firewall() {
    setup_nft_firewall
    setup_iptables_firewall
    docker_check_whitelist
}

# =========================================
# Network namespace
# =========================================

cleanup_namespace() {
    log "Cleaning up namespace"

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
    log "Setting up namespace"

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

    # Add new mapping first
    if ! ip netns exec "$NS" \
        jool_siit -i "$INSTANCE" eamt add \
        "$DUMMY_TARGET_V4" "$NEW_IPV6"; then

        log "Failed to add new EAMT mapping for $NEW_IPV6"
        return 1
    fi

    # Verify new mapping exists
    if ! ip netns exec "$NS" \
        jool_siit -i "$INSTANCE" eamt display --csv --no-headers | grep -q "^$NEW_IPV6/128,$DUMMY_TARGET_V4/32$"; then
        log "New EAMT mapping verification failed for $NEW_IPV6"
        # Try to remove the failed mapping
        ip netns exec "$NS" \
            jool_siit -i "$INSTANCE" eamt remove \
            "$DUMMY_TARGET_V4" "$NEW_IPV6" 2>/dev/null || true
        return 1
    fi

    # Remove old mapping if it exists
    if [ -n "$CURRENT_IPV6" ] && [ "$CURRENT_IPV6" != "$NEW_IPV6" ]; then
        ip netns exec "$NS" \
            jool_siit -i "$INSTANCE" eamt remove \
            "$DUMMY_TARGET_V4" "$CURRENT_IPV6" 2>/dev/null || true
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

# =========================================
# Special command for docker-firewall rehook
# =========================================

if [ "${1:-}" = "--firewall-rehook" ]; then
    setup_iptables_firewall
    docker_check_whitelist
    exit 0
fi

trap cleanup EXIT
trap 'exit 0' TERM INT HUP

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