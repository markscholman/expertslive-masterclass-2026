#!/usr/bin/env bash
# Run after Part B. Supply RG, CLIENT_IP, NEAR_FQDN and FAR_FQDN from deploy.sh.
set -euo pipefail
exec python3 "$(dirname "${BASH_SOURCE[0]}")/part-c-firewall.py"
