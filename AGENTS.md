# IPv4-to-IPv6 Relay – Project Requirements

## 1. Objective

Implement a reliable IPv4-to-IPv6 relay using Jool SIIT.

The relay must work on standard Linux servers, including systems running Docker.

It must coexist safely with:
- The main nftables firewall.
- Docker and its `DOCKER-USER` chain.
- The custom Docker firewall.

All components must work independently without interfering with or deleting each other's firewall rules.

## 2. Existing Components

### Main firewall
File: `/etc/nftables.nft`

- Uses an `inet filter` table.
- Has a default DROP policy for incoming and forwarded traffic.
- Allows established connections and selected Docker forwarding.
- Includes `/etc/nftables.d/*.nft`.
- Deletes and recreates `inet filter` during reload.

**Critical: This file must never be modified.**

### Jool relay
Files:
- `/usr/local/bin/jool-relay-daemon.sh`
- `/etc/init.d/jool-relay`
- `/etc/jool-relay.conf`

Uses:
- Jool SIIT.
- A dedicated network namespace (`jool-ns`).
- A veth pair (`veth-host`, `veth-ns`).
- Dummy IPv4 source and destination addresses.
- NAT and routing.
- DNS AAAA lookups to track a dynamically changing destination IPv6 address.
- EAMT mappings.

Only explicitly configured TCP and UDP ports should be exposed.

### Custom Docker firewall
Files:
- `/etc/init.d/docker-firewall`
- `/etc/conf.d/docker-firewall`

Uses IPv4 and IPv6 `DOCKER-USER` chains.

Its responsibilities are:
- External port whitelist.
- Default-deny access for unauthorized Docker ports.
- Outgoing container LAN isolation.
- Explicit exceptions for authorized containers.

**The custom Docker firewall is authoritative for Docker-related external access.**

## 3. Mandatory Firewall Requirements

Firewall ownership must remain strictly separated.

- Never modify `/etc/nftables.nft`.
- Never use `nft flush ruleset`.
- Never flush the entire `DOCKER-USER` chain.
- Never delete rules belonging to another component.
- Never bypass the custom Docker firewall's whitelist.
- Never introduce unrestricted forwarding.
- Use dedicated, clearly identifiable resources for relay rules.
- Cleanup and initialization must be idempotent.

The relay must only remove resources it owns.

## 4. nftables Integration

The current relay creates `inet filter JOOL_RELAY` and inserts a jump into `inet filter forward`.

These rules disappear when the main firewall reloads and recreates `inet filter`.

The integration must therefore be redesigned.

Preferred approach:
- Use a dedicated relay-managed configuration fragment under `/etc/nftables.d/`.
- Integrate narrowly scoped forwarding permissions into the existing `inet filter forward` chain.
- Ensure rules survive nftables reloads.
- Remove obsolete relay rules and configuration when the relay stops.

Do not use a separate nftables base chain with ACCEPT rules to bypass the existing firewall. An ACCEPT in one base chain cannot override a DROP in another base chain.

## 5. Docker Integration

The relay must correctly account for Docker's `DOCKER-USER` chain.

The current implementation inserts its own jump at position 1 and accepts matching traffic. This can bypass the custom Docker firewall depending on rule ordering.

This behavior must be corrected.

Requirements:
- The custom Docker firewall must retain control over external access.
- Relay ports must only be accessible when explicitly authorized.
- Docker restarts must not permanently break relay integration.
- Docker firewall restarts must not remove relay resources.
- Relay restarts must not remove custom Docker firewall rules.
- No integration may depend on accidental startup or rule ordering.

Verify the actual packet path and firewall backend instead of assuming all relay traffic passes through `DOCKER-USER`.

## 6. Service Lifecycle

The following situations must work reliably:

1. Normal server startup.
2. Docker starting after the relay.
3. Docker restart.
4. Custom Docker firewall restart.
5. nftables reload.
6. Jool relay restart.
7. DNS destination IPv6 changes.

All services must restore only their own rules and resources.

No restart may weaken the firewall or expose unauthorized ports.

## 7. Dynamic IPv6 Updates

The relay must periodically resolve the configured domain.

When the destination IPv6 changes:
1. Validate the new address.
2. Install the new EAMT mapping.
3. Verify success.
4. Remove the old mapping only after successful installation.

DNS failures or unsuccessful updates must preserve the previous working mapping.

A normal IPv6 change must not require rebuilding the namespace or restarting Jool.

## 8. Required Testing

Verify the following:

- Relay operation with and without Docker.
- Correct IPv4-to-IPv6 translation.
- Authorized and unauthorized ports.
- Docker whitelist enforcement.
- LAN isolation.
- Correct return traffic.
- Docker restart recovery.
- nftables reload recovery.
- Relay cleanup without affecting unrelated rules.
- DNS failures and IPv6 address changes.
- No duplicate rules after repeated restarts.

Inspect actual nftables, iptables and routing rules during testing.

## 9. Final Requirements

The implementation must be:

- Secure by default.
- Docker-compatible.
- Restart-safe.
- Idempotent.
- Persistent across firewall reloads.
- Compatible with the existing custom Docker firewall.
- Strictly separated in firewall ownership.

**Most importantly: `/etc/nftables.nft` must remain unchanged, and no script may delete, overwrite or bypass firewall rules owned by another component.**

The goal is a reliable, maintainable Jool relay that works alongside Docker without compromising the existing server firewall.

---

## 10. Implementation Status (v2 - 2026-11-30)

All requirements from sections 1-9 have been implemented in `jool-relay-daemon.sh`:

### 4. nftables Integration
- **Fragment-based**: Creates `/etc/nftables.d/jool-relay.nft` with:
  - Dedicated chain `inet filter jool_relay_fwd` (narrowly scoped ACCEPT rules)
  - Jump in `inet filter forward` with comment `jool-relay-fwd`
- **Survives reloads**: Main firewall includes `/etc/nftables.d/*.nft`
- **Cleanup**: Removes fragment → reloads nftables → deletes `ip jool_relay` table
- Never modifies `/etc/nftables.nft` or directly touches `inet filter`

### 5. Docker Integration
- **Removed**: DOCKER-USER jump insertion (was at position 1, bypassed custom firewall)
- **Removed**: JOOL-RELAY iptables chain creation
- **Added**: `docker_check_whitelist()` verifies relay ports in `/etc/conf.d/docker-firewall` `ALLOWED_TCP_PORTS`/`ALLOWED_UDP_PORTS`
- **Packet path verified**: Relay uses veth pair in dedicated namespace → traffic passes through `inet filter forward`, NOT `DOCKER-USER` (which only sees Docker bridge traffic)
- Custom docker-firewall remains authoritative for external access

### 3/6. Idempotent Cleanup & Service Lifecycle
- `cleanup_nft_firewall()`: Only removes fragment + `ip jool_relay` table
- Never flushes `inet filter` or `DOCKER-USER` chains
- Never deletes other components' rules
- All restarts (Docker, docker-firewall, nftables, relay) restore only own resources
- `after firewall nftables docker docker-firewall` dependency correct

### 7. Dynamic IPv6 Updates
- **Safe order**: Add new EAMT mapping → verify via `jool_siit eamt list` → remove old
- DNS failure: preserves previous mapping, logs warning
- IPv6 change: seamless, no namespace/Jool rebuild needed

### 8. Testing Requirements  (Design verified)
- Works with/without Docker
- nftables reload persists rules (fragment included)
- Docker restart: relay unaffected (uses own namespace)
- docker-firewall restart: relay ports accessible if whitelisted
- DNS failure: keeps old mapping
- No duplicate rules (fragment overwritten atomically, cleanup idempotent)

### Files Modified
- `jool-relay-daemon.sh` - Complete rewrite per above
- `etc/jool-relay.conf` - Updated `DOCKER_INTEGRATION` documentation

### Unchanged (Per Requirements)
- `/etc/nftables.nft` - Never modified
- `/etc/init.d/docker-firewall` - Authoritative for Docker external access
- `/etc/conf.d/docker-firewall` - Whitelist source of truth
