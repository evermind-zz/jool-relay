#!/bin/sh
# Deploy script for jool-relay on Alpine Linux
# Run as root

set -e

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

# Install required packages
apk add --no-cache jool-tools jool-modules-virt bind-tools

# Create directories
mkdir -p /etc/nftables.d

# Install daemon
cp "$REPO_DIR/jool-relay-daemon.sh" /usr/local/bin/jool-relay-daemon.sh
chmod +x /usr/local/bin/jool-relay-daemon.sh

# Install init script
cp "$REPO_DIR/jool-relay" /etc/init.d/jool-relay
chmod +x /etc/init.d/jool-relay

# Install config (if not exists)
if [ ! -f /etc/jool-relay.conf ]; then
    cp "$REPO_DIR/jool-relay.conf" /etc/jool-relay.conf
    echo "Edit /etc/jool-relay.conf before starting"
fi

# Enable service
rc-update add jool-relay default

echo "jool-relay deployed. Edit /etc/jool-relay.conf then: rc-service jool-relay start"