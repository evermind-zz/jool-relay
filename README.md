# Jool IPv4-to-IPv6 Relay

Reliable IPv4-to-IPv6 relay using Jool SIIT. Translates incoming IPv4 traffic on configured ports to a dynamic IPv6 destination address.

## Purpose

Expose IPv4-only services to IPv6 networks by translating traffic at the network layer. The relay tracks a dynamically changing destination IPv6 address via DNS AAAA lookups and updates EAMT mappings without rebuilding the namespace.

## Architecture

```
External Client (IPv4)
    |
    v
eth0: DNAT (ip jool_relay prerouting) -> 192.0.2.1
    |
    v
veth-host (169.254.1.1) -> veth-ns (169.254.1.2) [namespace: jool-ns]
    |
    v
Jool SIIT: 192.0.2.1 <-> <destination IPv6>
           192.0.2.2 <-> <source IPv6>
    |
    v
eth0: IPv6 packet to destination
```

Components:
- Dedicated network namespace (`jool-ns`) with veth pair (`veth-host`/`veth-ns`)
- Dummy IPv4 addresses (192.0.2.1 target, 192.0.2.2 source) for SIIT translation
- nftables fragment (`/etc/nftables.d/jool-relay.nft`) with `jool_relay_fwd` chain
- Dedicated NAT table (`ip jool_relay`) for DNAT/SNAT
- iptables/ip6tables ACCEPT rules in DOCKER-USER for Docker coexistence
- DNS polling every 60s to track destination IPv6 changes

## Firewall Integration

- Never modifies `/etc/nftables.nft` (main firewall is not altered at all)
- Uses `/etc/nftables.d/jool-relay.nft` fragment (survives nftables reloads)
- Dedicated `ip jool_relay` table for NAT (safe to remove on cleanup)
- nftables `inet filter jool_relay_fwd` chain for forwarding permissions
- iptables/ip6tables ACCEPT rules in DOCKER-USER for Docker coexistence

## Docker Integration (Optional)

The project [docker-firewall](https://github.com/evermind-zz/docker-firewall) is **optional** and not required for jool-relay to function. It is only useful if you run Docker on Alpine Linux and want container port whitelisting and LAN isolation. If Docker is not installed, the relay operates standalone using only nftables.

When Docker is running:
- `jool-relay` verifies configured ports are whitelisted in `/etc/conf.d/docker-firewall`
- iptables/ip6tables ACCEPT rules are added to DOCKER-USER for relay traffic
- Relay traffic uses the dedicated veth pair, not Docker bridges

## Service Lifecycle

Init script: `/etc/init.d/jool-relay`
Dependencies: `need net`, `after firewall nftables docker docker-firewall`

Supports: normal startup, Docker restart, nftables reload, DNS IPv6 changes.
Idempotent cleanup (only removes relay-owned resources).

## Configuration

File: `/etc/jool-relay.conf`

| Setting | Description | Default |
|---------|-------------|---------|
| `DOMAIN` | DNS name to resolve for destination IPv6 | (required) |
| `VPS_RELAY_V6` | Source IPv6 address for relay | (required) |
| `UDP_PORTS` | Space-separated UDP ports to expose | `54325 54326` |
| `TCP_PORTS` | Space-separated TCP ports to expose | `443 8443` |
| `EXT_IF` | External network interface | `eth0` |
| `INTERVAL` | DNS polling interval (seconds) | `60` |
| `DOCKER_INTEGRATION` | `auto`/`yes`/`no` | `auto` |

## Basic Usage

1. Edit `/etc/jool-relay.conf` with your domain and IPv6 address
2. (Optional) If running Docker, whitelist relay ports in `/etc/conf.d/docker-firewall`:
   ```
   ALLOWED_TCP_PORTS="443,8443"
   ALLOWED_UDP_PORTS="54325,54326"
   ```
   Or use named groups:
   ```
   ALLOWED_TCP_PORTS_jool_relay="443,8443"
   ALLOWED_UDP_PORTS_jool_relay="54325,54326"
   ```
3. Start: `rc-service jool-relay start`
4. Enable on boot: `rc-update add jool-relay default`

## Required Packages (Alpine)

- `jool-tools` (Jool SIIT)
- `nftables`
- `iproute2`
- `bind-tools` (for dig)
- `iptables`
- `ip6tables`
- `openrc`

## Files

- `/usr/local/bin/jool-relay-daemon.sh` - Main daemon
- `/etc/init.d/jool-relay` - OpenRC service
- `/etc/jool-relay.conf` - Configuration
- `/etc/nftables.d/jool-relay.nft` - nftables fragment (generated)
- `/etc/nftables.nft` - Main firewall (never modified)
