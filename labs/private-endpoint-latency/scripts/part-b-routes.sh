#!/usr/bin/env bash
# ============================================================================
#  PART B — "Your routes might be lying"
# ----------------------------------------------------------------------------
#  Run this FROM your machine (it drives `az` locally and SSHes to the client
#  VM for traceroute). Requires DEPLOY_FIREWALL=1 on deploy.sh first.
#
#  Usage:
#    RG=rg-pe-latency-lab CLIENT_IP=x.x.x.x ADMIN_USER=azureuser \
#      ./scripts/part-b-routes.sh
# ============================================================================
set -euo pipefail

# ---- Config (override via env) -------------------------------------------
RG="${RG:-rg-pe-latency-lab}"
ADMIN_USER="${ADMIN_USER:-azureuser}"
CLIENT_IP="${CLIENT_IP:?Set CLIENT_IP=<client VM public IP> (from deploy.sh output)}"
SSH_OPTS="${SSH_OPTS:--o StrictHostKeyChecking=accept-new -o ConnectTimeout=10}"

command -v az >/dev/null || { echo "ERROR: Azure CLI (az) not found." >&2; exit 1; }
source "$(dirname "${BASH_SOURCE[0]}")/subscription.sh"
az account show >/dev/null 2>&1 || { echo "ERROR: Not logged in. Run: az login" >&2; exit 1; }

line() { printf -- '=%.0s' {1..76}; echo; }
pause() { if [[ "${NONINTERACTIVE:-0}" != "1" ]]; then read -r -p ">> Press Enter to continue..." _; fi; }

# ---- Discover the deployed names from the lab --------------------------
echo "Reading lab resource names from RG '$RG'..."
VNET="$(az network vnet list -g "$RG" --query "[?name=='vnet-pelab'].name | [0]" -o tsv)"
VNET="${VNET:-vnet-pelab}"
CLIENT_SUBNET="${CLIENT_SUBNET:-snet-client}"
PE_SUBNET="${PE_SUBNET:-snet-pe}"
PE_SUBNET_PREFIX="${PE_SUBNET_PREFIX:-10.20.2.0/24}"
ROUTE_TABLE="${ROUTE_TABLE:-rt-client-to-fw}"

# Client NIC name (from main.bicep this is 'nic-client').
NIC="${NIC:-nic-client}"

# Azure Firewall private IP (next hop for all our UDRs).
FW_IP="${FW_IP:-$(az network firewall show -n azfw-pelab -g "$RG" \
  --query "ipConfigurations[0].privateIPAddress" -o tsv 2>/dev/null || true)}"
if [[ -z "${FW_IP:-}" ]]; then
  echo "ERROR: Could not find Azure Firewall 'azfw-pelab'. Did you deploy with DEPLOY_FIREWALL=1?" >&2
  exit 1
fi
echo "Azure Firewall private IP (UDR next hop): $FW_IP"

# Discover the two PE NIC private IPs (the /32s we'll try to override).
# Use a while-read loop instead of `mapfile` (bash 3.2 on stock macOS lacks it).
echo "Discovering Private Endpoint IPs..."
PE_IPS=()
while IFS= read -r line; do PE_IPS+=("$line"); done < <(az network private-endpoint list -g "$RG" \
  --query "[].customDnsConfigs[].ipAddresses[]" -o tsv | sort -u)
if [[ "${#PE_IPS[@]}" -eq 0 ]]; then
  # Fallback: read from the PE NICs directly.
  PE_IPS=()
  while IFS= read -r line; do PE_IPS+=("$line"); done < <(az network nic list -g "$RG" \
    --query "[?contains(name,'pe-')].ipConfigurations[].privateIPAddress" -o tsv | sort -u)
fi
echo "Private Endpoint IPs: ${PE_IPS[*]:-<none found>}"
# VERIFY-IN-TEST: confirm customDnsConfigs[].ipAddresses[] returns the PE IPs on
# your CLI/API version. If empty, the NIC fallback above should populate PE_IPS.

# Helper: run a command on the client VM over SSH.
on_vm() { ssh $SSH_OPTS "${ADMIN_USER}@${CLIENT_IP}" "$@"; }

# ===========================================================================
line
echo "  STEP 1 — The injected /32 routes (the truth the SDN programmed)"
line
# Exact command from KB section 2:
#   az network nic show-effective-route-table -n hubvmVMNic -g \$rg -o table
echo "+ az network nic show-effective-route-table -n $NIC -g $RG -o table"
az network nic show-effective-route-table -n "$NIC" -g "$RG" -o table
cat <<'EOF'

Look for the InterfaceEndpoint rows — one /32 per Private Endpoint:

  Source   State   Address Prefix   Next Hop Type
  Default  Active  10.20.2.4/32     InterfaceEndpoint
  Default  Active  10.20.2.5/32     InterfaceEndpoint

Record the actual active rows for your client NIC before creating the user routes.
EOF
# VERIFY-IN-TEST: capture the EXACT effective-route output here (column order,
# whether the /32s show as 'InterfaceEndpoint' vs 'Other', and the real PE IPs).
pause

# ===========================================================================
line
echo "  STEP 2 — Legacy /32 UDRs -> firewall (the method that used to work)"
line
echo "Associating route table '$ROUTE_TABLE' to subnet '$CLIENT_SUBNET'..."
echo "+ az network vnet subnet update -n $CLIENT_SUBNET --vnet-name $VNET -g $RG --route-table $ROUTE_TABLE"
az network vnet subnet update -n "$CLIENT_SUBNET" --vnet-name "$VNET" -g "$RG" \
  --route-table "$ROUTE_TABLE" -o none

# Add one /32 UDR per PE IP, next hop = Azure Firewall (KB section 2, Method A):
#   AddressPrefix    NextHopIpAddress   NextHopType
#   10.13.77.4/32    10.13.76.68        VirtualAppliance
i=0
for ip in "${PE_IPS[@]}"; do
  i=$((i + 1))
  echo "+ az network route-table route create -n pe-${i}-to-fw -g $RG --route-table-name $ROUTE_TABLE \\"
  echo "    --address-prefix ${ip}/32 --next-hop-type VirtualAppliance --next-hop-ip-address $FW_IP"
  az network route-table route create -n "pe-${i}-to-fw" -g "$RG" \
    --route-table-name "$ROUTE_TABLE" \
    --address-prefix "${ip}/32" \
    --next-hop-type VirtualAppliance \
    --next-hop-ip-address "$FW_IP" -o none
done

echo
echo "Re-reading the client NIC effective routes (give the SDN ~30-60s to converge)..."
sleep 30
echo "+ az network nic show-effective-route-table -n $NIC -g $RG -o table"
az network nic show-effective-route-table -n "$NIC" -g "$RG" -o table

echo
echo "Traceroute from the client VM to a PE (TCP/443):"
for ip in "${PE_IPS[@]}"; do
  echo "-> $ip"
  on_vm "sudo traceroute -T -p 443 -m 5 -w 2 $ip || true"
  echo
done
cat <<EOF

Read the Source, State and Next Hop for each PE. In the rehearsal, the user /32s
were active and the system /32s were invalid on both tiers. Compare far RTT
with the direct Part A baseline. A fast TCP response can precede an HTTPS allow rule.
EOF
pause

# ===========================================================================
line
echo "  STEP 3 — The real fix: PE network policies + a summary UDR"
line
# KB section 2, Method B — the GA (Aug 2022) supported fix:
echo "Enabling RouteTableEnabled PE network policies on the PE subnet..."
echo "+ az network vnet subnet update -n $PE_SUBNET --vnet-name $VNET -g $RG --ple-network-policies RouteTableEnabled"
az network vnet subnet update -n "$PE_SUBNET" --vnet-name "$VNET" -g "$RG" \
  --ple-network-policies RouteTableEnabled -o none

echo "Removing the legacy /32 UDRs and adding ONE summary UDR for the whole PE subnet..."
i=0
for _ in "${PE_IPS[@]}"; do
  i=$((i + 1))
  az network route-table route delete -n "pe-${i}-to-fw" -g "$RG" \
    --route-table-name "$ROUTE_TABLE" -o none 2>/dev/null || true
done

# Single summary UDR (KB section 2, Method B):  10.13.77.0/24 -> VirtualAppliance
echo "+ az network route-table route create -n pe-subnet-to-fw -g $RG --route-table-name $ROUTE_TABLE \\"
echo "    --address-prefix $PE_SUBNET_PREFIX --next-hop-type VirtualAppliance --next-hop-ip-address $FW_IP"
az network route-table route create -n "pe-subnet-to-fw" -g "$RG" \
  --route-table-name "$ROUTE_TABLE" \
  --address-prefix "$PE_SUBNET_PREFIX" \
  --next-hop-type VirtualAppliance \
  --next-hop-ip-address "$FW_IP" -o none

echo
echo "Re-reading effective routes (allow the SDN ~30-60s to converge)..."
sleep 30
echo "+ az network nic show-effective-route-table -n $NIC -g $RG -o table"
az network nic show-effective-route-table -n "$NIC" -g "$RG" -o table

echo
echo "Traceroute from the client VM, now expecting the firewall in path:"
for ip in "${PE_IPS[@]}"; do
  echo "-> $ip"
  on_vm "sudo traceroute -T -p 443 -m 5 -w 2 $ip || true"
  echo
done
cat <<EOF

Check for an active 10.20.2.0/24 user route through the firewall and compare
the far traceroute with Part A. Part C tests application access.
Use the full Part C command in the deploy output, including both Blob FQDNs.
EOF
