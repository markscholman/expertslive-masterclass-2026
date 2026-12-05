#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
============================================================================
  PART B — "Your routes might be lying"   (PowerShell variant of part-b-routes.sh)
----------------------------------------------------------------------------
  Run this FROM your machine (it drives `az` locally and SSHes to the client
  VM for traceroute). Requires the firewall deploy first
  (./deploy.ps1 -DeployFirewall 1, or DEPLOY_FIREWALL=1 ./deploy.sh).

  Usage (parameters or the same env vars as part-b-routes.sh both work):
    ./part-b-routes.ps1 -ClientIp x.x.x.x -Rg rg-pe-latency-lab -AdminUser azureuser
    # or:  $env:CLIENT_IP='x.x.x.x'; ./part-b-routes.ps1
============================================================================
#>
[CmdletBinding()]
param(
  [string]$Rg             = ($env:RG              ?? 'rg-pe-latency-lab'),
  [string]$AdminUser      = ($env:ADMIN_USER      ?? 'azureuser'),
  [string]$ClientIp       = $env:CLIENT_IP,
  [string]$Vnet           = ($env:VNET            ?? 'vnet-pelab'),
  [string]$ClientSubnet   = ($env:CLIENT_SUBNET   ?? 'snet-client'),
  [string]$PeSubnet       = ($env:PE_SUBNET       ?? 'snet-pe'),
  [string]$PeSubnetPrefix = ($env:PE_SUBNET_PREFIX ?? '10.20.2.0/24'),
  [string]$RouteTable     = ($env:ROUTE_TABLE     ?? 'rt-client-to-fw'),
  [string]$Nic            = ($env:NIC             ?? 'nic-client'),
  [string]$FwIp           = $env:FW_IP
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# az/ssh do not throw in PowerShell; we check $LASTEXITCODE explicitly (and keep
# native error-action off so the tolerant `2>$null` deletes below don't throw).
$PSNativeCommandUseErrorActionPreference = $false

# ---- Helpers --------------------------------------------------------------
# Plain functions using the automatic $args (NOT advanced functions — a param()
# block would make `-o` bind to -OutVariable instead of passing through to az).
function Invoke-AzNone {
  & az @args
  if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed (exit $LASTEXITCODE)" }
}
function Invoke-AzOut {
  $out = & az @args
  if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed (exit $LASTEXITCODE)" }
  return $out
}
function Write-Rule { Write-Host ('=' * 76) }
function Invoke-Pause {
  if ($env:NONINTERACTIVE -ne '1') { Read-Host '>> Press Enter to continue' | Out-Null }
}
function Invoke-OnVm([string]$RemoteCommand) {
  ssh @SshOpts "$AdminUser@$ClientIp" $RemoteCommand
}

# ---- Prereqs --------------------------------------------------------------
if (-not $ClientIp) { throw 'Set -ClientIp <client VM public IP> (or $env:CLIENT_IP) — see deploy output.' }
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI (az) not found.' }
. (Join-Path $PSScriptRoot "subscription.ps1")
& az account show 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Not logged in. Run: az login' }

$SshOpts = if ($env:SSH_OPTS) { $env:SSH_OPTS -split '\s+' }
           else { @('-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=10') }

# ---- Discover the deployed names from the lab --------------------------
Write-Host "Reading lab resource names from RG '$Rg'..."
$found = Invoke-AzOut network vnet list -g $Rg --query "[?name=='vnet-pelab'].name | [0]" -o tsv
if ($found) { $Vnet = $found }

# Azure Firewall private IP (next hop for all our UDRs).
if (-not $FwIp) {
  $FwIp = & az network firewall show -n azfw-pelab -g $Rg --query "ipConfigurations[0].privateIPAddress" -o tsv 2>$null
}
if (-not $FwIp) {
  throw "Could not find Azure Firewall 'azfw-pelab'. Did you deploy with the firewall (-DeployFirewall 1)?"
}
Write-Host "Azure Firewall private IP (UDR next hop): $FwIp"

# Discover the two PE NIC private IPs (the /32s we'll try to override).
Write-Host 'Discovering Private Endpoint IPs...'
$PeIps = @(Invoke-AzOut network private-endpoint list -g $Rg --query "[].customDnsConfigs[].ipAddresses[]" -o tsv |
    Where-Object { $_ } | Sort-Object -Unique)
if ($PeIps.Count -eq 0) {
  # Fallback: read from the PE NICs directly.
  $PeIps = @(Invoke-AzOut network nic list -g $Rg --query "[?contains(name, 'pe-')].ipConfigurations[].privateIPAddress" -o tsv |
      Where-Object { $_ } | Sort-Object -Unique)
}
$peIpsDisplay = if ($PeIps.Count) { $PeIps -join ' ' } else { '<none found>' }
Write-Host "Private Endpoint IPs: $peIpsDisplay"
# VERIFY-IN-TEST: confirm customDnsConfigs[].ipAddresses[] returns the PE IPs on
# your CLI/API version. If empty, the NIC fallback above should populate PeIps.

# ===========================================================================
Write-Rule
Write-Host '  STEP 1 — The injected /32 routes (the truth the SDN programmed)'
Write-Rule
# Exact command from KB section 2:
#   az network nic show-effective-route-table -n hubvmVMNic -g $rg -o table
Write-Host "+ az network nic show-effective-route-table -n $Nic -g $Rg -o table"
Invoke-AzNone network nic show-effective-route-table -n $Nic -g $Rg -o table
Write-Host @'

Look for the InterfaceEndpoint rows — one /32 per Private Endpoint:

  Source   State   Address Prefix   Next Hop Type
  Default  Active  10.20.2.4/32     InterfaceEndpoint
  Default  Active  10.20.2.5/32     InterfaceEndpoint

Record the actual active rows for your client NIC before creating the user routes.
'@
# VERIFY-IN-TEST: capture the EXACT effective-route output here (column order,
# whether the /32s show as 'InterfaceEndpoint' vs 'Other', and the real PE IPs).
Invoke-Pause

# ===========================================================================
Write-Rule
Write-Host '  STEP 2 — Legacy /32 UDRs -> firewall (the method that used to work)'
Write-Rule
Write-Host "Associating route table '$RouteTable' to subnet '$ClientSubnet'..."
Write-Host "+ az network vnet subnet update -n $ClientSubnet --vnet-name $Vnet -g $Rg --route-table $RouteTable"
Invoke-AzNone network vnet subnet update -n $ClientSubnet --vnet-name $Vnet -g $Rg --route-table $RouteTable -o none

# Add one /32 UDR per PE IP, next hop = Azure Firewall (KB section 2, Method A):
#   AddressPrefix    NextHopIpAddress   NextHopType
#   10.13.77.4/32    10.13.76.68        VirtualAppliance
$i = 0
foreach ($ip in $PeIps) {
  $i++
  Write-Host "+ az network route-table route create -n pe-$i-to-fw -g $Rg --route-table-name $RouteTable \"
  Write-Host "    --address-prefix $ip/32 --next-hop-type VirtualAppliance --next-hop-ip-address $FwIp"
  Invoke-AzNone network route-table route create -n "pe-$i-to-fw" -g $Rg `
    --route-table-name $RouteTable --address-prefix "$ip/32" `
    --next-hop-type VirtualAppliance --next-hop-ip-address $FwIp -o none
}

Write-Host ''
Write-Host 'Re-reading the client NIC effective routes (give the SDN ~30-60s to converge)...'
Start-Sleep -Seconds 30
Write-Host "+ az network nic show-effective-route-table -n $Nic -g $Rg -o table"
Invoke-AzNone network nic show-effective-route-table -n $Nic -g $Rg -o table

Write-Host ''
Write-Host 'Traceroute from the client VM to a PE (TCP/443):'
foreach ($ip in $PeIps) {
  Write-Host "-> $ip"
  Invoke-OnVm "sudo traceroute -T -p 443 -m 5 -w 2 $ip || true"
  Write-Host ''
}
Write-Host @'

Read the Source, State and Next Hop for each PE. In the rehearsal, the user /32s
were active and the system /32s were invalid on both tiers. Compare far RTT
with the direct Part A baseline. A fast TCP response can precede an HTTPS allow rule.
'@
Invoke-Pause

# ===========================================================================
Write-Rule
Write-Host '  STEP 3 — The real fix: PE network policies + a summary UDR'
Write-Rule
# KB section 2, Method B — the GA (Aug 2022) supported fix:
Write-Host 'Enabling RouteTableEnabled PE network policies on the PE subnet...'
Write-Host "+ az network vnet subnet update -n $PeSubnet --vnet-name $Vnet -g $Rg --ple-network-policies RouteTableEnabled"
Invoke-AzNone network vnet subnet update -n $PeSubnet --vnet-name $Vnet -g $Rg --ple-network-policies RouteTableEnabled -o none

Write-Host 'Removing the legacy /32 UDRs and adding ONE summary UDR for the whole PE subnet...'
$i = 0
foreach ($ip in $PeIps) {
  $i++
  # Tolerant delete (route may already be gone) — call az directly, ignore failure.
  & az network route-table route delete -n "pe-$i-to-fw" -g $Rg --route-table-name $RouteTable -o none 2>$null
}

# Single summary UDR (KB section 2, Method B):  10.13.77.0/24 -> VirtualAppliance
Write-Host "+ az network route-table route create -n pe-subnet-to-fw -g $Rg --route-table-name $RouteTable \"
Write-Host "    --address-prefix $PeSubnetPrefix --next-hop-type VirtualAppliance --next-hop-ip-address $FwIp"
Invoke-AzNone network route-table route create -n 'pe-subnet-to-fw' -g $Rg `
  --route-table-name $RouteTable --address-prefix $PeSubnetPrefix `
  --next-hop-type VirtualAppliance --next-hop-ip-address $FwIp -o none

Write-Host ''
Write-Host 'Re-reading effective routes (allow the SDN ~30-60s to converge)...'
Start-Sleep -Seconds 30
Write-Host "+ az network nic show-effective-route-table -n $Nic -g $Rg -o table"
Invoke-AzNone network nic show-effective-route-table -n $Nic -g $Rg -o table

Write-Host ''
Write-Host 'Traceroute from the client VM, now expecting the firewall in path:'
foreach ($ip in $PeIps) {
  Write-Host "-> $ip"
  Invoke-OnVm "sudo traceroute -T -p 443 -m 5 -w 2 $ip || true"
  Write-Host ''
}
Write-Host @"

Check for an active 10.20.2.0/24 user route through the firewall and compare
the far traceroute with Part A. Part C tests application access.
Use the full Part C command in the deploy output, including both Blob FQDNs.
"@
