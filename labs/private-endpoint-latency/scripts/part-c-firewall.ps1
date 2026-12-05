#!/usr/bin/env pwsh
#Requires -Version 7.0
[CmdletBinding()]
param(
  [string]$Rg         = ($env:RG         ?? 'rg-pe-latency-lab'),
  [string]$AdminUser  = ($env:ADMIN_USER ?? 'azureuser'),
  [string]$ClientIp   = $env:CLIENT_IP,
  [string]$FarFqdn    = $env:FAR_FQDN,
  [string]$NearFqdn   = $env:NEAR_FQDN,
  [string]$FwName     = ($env:FW_NAME    ?? 'azfw-pelab'),
  [string]$FwPolicy   = ($env:FW_POLICY  ?? 'azfwpolicy-pelab'),
  [string]$Rcg        = ($env:RCG        ?? 'pelab-app-rules'),
  [string]$HubVnet    = ($env:HUB_VNET   ?? 'vnet-hub'),
  [string]$BlobZone   = ($env:BLOB_ZONE  ?? 'privatelink.blob.core.windows.net'),
  [string]$HubDnsLink = $env:HUB_DNS_LINK,
  [string]$FwIp       = $env:FW_IP
)

$ErrorActionPreference = 'Stop'
$python = Get-Command python3,python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $python) { throw 'Part C requires Python 3 on the workstation.' }
$process = [System.Diagnostics.ProcessStartInfo]::new()
$process.FileName = $python.Source
$process.UseShellExecute = $false
$process.ArgumentList.Add((Join-Path $PSScriptRoot 'part-c-firewall.py'))
$config = @{
  RG=$Rg; ADMIN_USER=$AdminUser; CLIENT_IP=$ClientIp; FAR_FQDN=$FarFqdn; NEAR_FQDN=$NearFqdn
  FW_NAME=$FwName; FW_POLICY=$FwPolicy; RCG=$Rcg; HUB_VNET=$HubVnet; BLOB_ZONE=$BlobZone
  HUB_DNS_LINK=$HubDnsLink; FW_IP=$FwIp
}
foreach ($key in $config.Keys) {
  if ($config[$key]) { $process.Environment[$key] = $config[$key] }
}
$child = [System.Diagnostics.Process]::Start($process)
$child.WaitForExit()
exit $child.ExitCode
