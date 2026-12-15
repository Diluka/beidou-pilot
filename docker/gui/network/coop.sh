#!/bin/bash
set -euo pipefail
# The launcher connects this interface after Compose starts the container.
# Never allow the destination via the game network or the default route.
[[ ${BEIDOU_COOP_GATEWAY:-} =~ ^10\.[0-9]{1,3}\.[0-9]{1,3}\.2$ ]] || exit 1
iptables -A OUTPUT -o coop0 -p tcp -d "$BEIDOU_COOP_GATEWAY" --dport 3000 -j ACCEPT
