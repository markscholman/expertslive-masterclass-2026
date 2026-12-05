#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
============================================================================
  Private Endpoint latency reveal — run ON the client VM.
  (PowerShell variant of lab-on-vm.sh — keep the two in sync if you edit.)

  Needs `dig` and `mtr`, so this runs under pwsh on the Linux client VM. It is
  a 1:1 translation of the bash original, not a Windows-only variant.

  Usage: pwsh lab-on-vm.ps1 -Near <near-blob-fqdn> -Far <far-blob-fqdn>
============================================================================
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory, HelpMessage = 'NEAR storage blob FQDN')][string]$Near,
  [Parameter(Mandatory, HelpMessage = 'FAR storage blob FQDN')][string]$Far
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Write-Rule { Write-Host ('-' * 72) }

Write-Host ''
Write-Rule
Write-Host '  STEP 1 - DNS: where do these FQDNs resolve?'
Write-Rule
foreach ($fqdn in @($Near, $Far)) {
  Write-Host "-> $fqdn"
  dig +noall +answer $fqdn
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  Write-Host ''
}
Write-Host "Check both A records against the PE subnet: 10.20.2.0/24 (simple) or 10.30.1.0/24 (cross-region)."
Write-Host ''

Write-Rule
Write-Host '  STEP 2 - Latency: mtr -T -P 443 (TCP SYN to the data plane)'
Write-Rule
Write-Host "-> NEAR storage ($Near)"
mtr -T -P 443 -c 20 --report --no-dns $Near
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Write-Host ''
Write-Host "-> FAR storage ($Far)"
mtr -T -P 443 -c 20 --report --no-dns $Far
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Write-Host ''

Write-Rule
Write-Host '  READ THE RESULTS'
Write-Rule
Write-Host 'Compare the Avg RTT and loss at each destination. Expect a lower RTT for NEAR storage.'
Write-Host 'If either destination has no replies, the latency comparison is inconclusive.'
