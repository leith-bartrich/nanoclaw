#!/bin/bash
#
# NanoClaw Network Isolation Setup
#
# Creates Docker networks and configures iptables rules to block LAN access
# for containers on the restricted network.
#
# Usage: bash setup-networks.sh
#
# This script requires sudo for iptables configuration.
# Only needs to be run once - rules persist across reboots via iptables-persistent.
#

set -e

echo "=== NanoClaw Network Isolation Setup ==="
echo

# Check for Docker
if ! command -v docker &> /dev/null; then
    echo "Error: Docker is not installed or not in PATH"
    exit 1
fi

# Check Docker is running
if ! docker info &> /dev/null; then
    echo "Error: Docker daemon is not running"
    exit 1
fi

# Create networks (idempotent)
echo "Creating Docker networks..."
docker network create nanoclaw-full 2>/dev/null && echo "  Created: nanoclaw-full" || echo "  Exists: nanoclaw-full"
docker network create nanoclaw-restricted 2>/dev/null && echo "  Created: nanoclaw-restricted" || echo "  Exists: nanoclaw-restricted"
echo

# Get restricted network subnet
echo "Getting restricted network subnet..."
SUBNET=$(docker network inspect nanoclaw-restricted --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')

if [ -z "$SUBNET" ]; then
    echo "Error: Could not determine subnet for nanoclaw-restricted network"
    exit 1
fi

echo "  Subnet: $SUBNET"
echo

# Check if rules already exist
echo "Checking existing iptables rules..."
RULES_EXIST=false
if sudo iptables -C DOCKER-USER -s "$SUBNET" -d 10.0.0.0/8 -j DROP 2>/dev/null; then
    RULES_EXIST=true
fi

if [ "$RULES_EXIST" = true ]; then
    echo "  iptables rules already configured"
else
    echo "Adding iptables rules to block LAN access..."

    # Block RFC 1918 private address ranges
    sudo iptables -I DOCKER-USER -s "$SUBNET" -d 10.0.0.0/8 -j DROP
    echo "  Blocked: 10.0.0.0/8"

    sudo iptables -I DOCKER-USER -s "$SUBNET" -d 172.16.0.0/12 -j DROP
    echo "  Blocked: 172.16.0.0/12"

    sudo iptables -I DOCKER-USER -s "$SUBNET" -d 192.168.0.0/16 -j DROP
    echo "  Blocked: 192.168.0.0/16"
fi
echo

# Install iptables-persistent if not present
echo "Ensuring iptables-persistent is installed..."
if dpkg -l | grep -q iptables-persistent; then
    echo "  Already installed"
else
    echo "  Installing iptables-persistent..."
    # Auto-accept prompts to save current rules
    echo iptables-persistent iptables-persistent/autosave_v4 boolean true | sudo debconf-set-selections
    echo iptables-persistent iptables-persistent/autosave_v6 boolean true | sudo debconf-set-selections
    sudo apt install -y iptables-persistent
fi
echo

# Save rules
echo "Saving iptables rules..."
sudo netfilter-persistent save
echo

echo "=== Setup Complete ==="
echo
echo "Network isolation is now configured:"
echo "  - nanoclaw-full: Full LAN + internet access (main group)"
echo "  - nanoclaw-restricted: Internet only, LAN blocked (non-main groups)"
echo
echo "To verify, run:"
echo "  docker run --rm --network nanoclaw-restricted alpine ping -c1 -W2 192.168.1.1"
echo "  (should timeout/fail)"
echo
echo "  docker run --rm --network nanoclaw-restricted alpine ping -c1 8.8.8.8"
echo "  (should succeed)"
