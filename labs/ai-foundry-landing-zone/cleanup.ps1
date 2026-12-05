#Requires -Version 7.0
<#
============================================================================
  Tear down the AI Foundry landing-zone lab — IN THE CORRECT ORDER.
  (PowerShell variant of cleanup.sh.)

  *** THE ORDER MATTERS. ***
  The Standard Agent places a service-association-link (SAL) on the delegated
  agent subnet (Microsoft.App/environments). While the Foundry resource exists —
  including in its SOFT-DELETED state — that SAL blocks deletion of the subnet
  and therefore the spoke VNet. So this script:
    1. deletes the Foundry account (soft delete)
    2. PURGES it (releases the SAL)
    3. only THEN deletes the resource group (VNet, firewall, PEs, data, etc.)

  Usage:
    ./cleanup.ps1 -Rg rg-ai-foundry-lz-lab   # prompts for confirmation
    ./cleanup.ps1 -Confirm1 1                # no prompt (scripted)
    $env:CONFIRM='1'; ./cleanup.ps1
============================================================================
#>
[CmdletBinding()]
param(
  [string]$Rg       = ($env:RG      ?? 'rg-ai-foundry-lz-lab'),
  [string]$Confirm1 = ($env:CONFIRM ?? '')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Get-Command az -ErrorAction SilentlyContinue)) { Write-Error "Azure CLI (az) not found."; exit 1 }
& az account show 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Error "Not logged in. Run: az login"; exit 1 }

$exists = & az group exists -n $Rg
if ($LASTEXITCODE -ne 0) { throw "Could not verify $Rg" }
if ($exists -eq 'false') { Write-Host "Group '$Rg' is already absent."; exit 0 }
if ($exists -ne 'true') { throw "Unexpected existence result for $Rg" }

Write-Host "This will DELETE + PURGE the Foundry resource, then delete resource group: $Rg"
& az resource list -g $Rg --query "[].{name:name, type:type}" -o table

if ($Confirm1 -ne '1') {
  $answer = Read-Host "Type the resource group name to confirm teardown"
  if ($answer -ne $Rg) { Write-Host "Name mismatch. Aborting."; exit 1 }
}

# ---- 1) Find the Foundry (Cognitive Services AIServices) account(s) -------
Write-Host "Locating Foundry account(s) in '$Rg'..."
$foundryAccts = @(& az cognitiveservices account list -g $Rg --query "[?kind=='AIServices'].name" -o tsv 2>$null | Where-Object { $_ })
if ($LASTEXITCODE -ne 0) { throw "Could not list Foundry accounts in $Rg" }
if ($foundryAccts.Count -eq 0) { Write-Host "  (no AIServices account found — maybe already removed; continuing to RG delete.)" }

# ---- 2) Delete + PURGE each Foundry account (releases the subnet SAL) ------
foreach ($acct in $foundryAccts) {
  if (-not $acct) { continue }
  $loc = & az cognitiveservices account show -g $Rg -n $acct --query location -o tsv 2>$null
  if ($LASTEXITCODE -ne 0) { throw "Could not read the location of $acct" }
  $projects = & az cognitiveservices account project list -g $Rg -n $acct --query '[].name' -o tsv
  if ($LASTEXITCODE -ne 0) { throw "Could not list projects in $acct" }
  foreach ($project in $projects) {
    $project = ($project -split "/")[-1]
    Write-Host "Deleting project '$project' from '$acct'..."
    & az cognitiveservices account project delete -g $Rg -n $acct --project-name $project -o none
    if ($LASTEXITCODE -ne 0) { throw "Project deletion failed for $project" }
  }
  Write-Host "Deleting Foundry account '$acct' (soft delete)..."
  & az cognitiveservices account delete -g $Rg -n $acct -o none
  if ($LASTEXITCODE -ne 0) { throw "Account deletion failed for $acct" }

  Write-Host "Purging Foundry account '$acct' (removes the soft-deleted copy + its subnet SAL)..."
  $purged = $false
  for ($a=1; $a -le 6; $a++) {
    & az cognitiveservices account purge -g $Rg -n $acct -l $loc -o none 2>$null
    if ($LASTEXITCODE -eq 0) { $purged = $true; Write-Host "  purged '$acct'."; break }
    Write-Host "  (not purgeable yet — retrying in 15s, attempt $a/6)"
    Start-Sleep 15
  }
  if (-not $purged) { throw "Purge failed for $acct in $Rg" }
}

# Recover a previous interrupted teardown using only this group's deleted accounts.
$deleted = & az cognitiveservices account list-deleted --query '[].[id,location,name]' -o tsv
if ($LASTEXITCODE -ne 0) { throw 'Could not list deleted accounts.' }
foreach ($row in $deleted) {
  $id, $loc, $name = $row -split "`t"
  if ($id -notlike "*/resourceGroups/$Rg/deletedAccounts/$name") { continue }
  & az cognitiveservices account purge -g $Rg -l $loc -n $name -o none
  if ($LASTEXITCODE -ne 0) { throw "Purge failed for $name in $Rg" }
}

# ---- 3) NOW delete the resource group (VNet, firewall, PEs, data, etc.) ----
Write-Host "Deleting resource group '$Rg' (the SAL is released, so the spoke VNet can go)..."
& az group delete -n $Rg --yes --no-wait
if ($LASTEXITCODE -ne 0) { throw "az group delete failed (exit $LASTEXITCODE)" }
Write-Host "Delete started (background). Verify later with: az group show -n $Rg"
Write-Host ""
Write-Host "If the RG delete ever hangs on the spoke VNet, re-run this script — step 2 (purge)"
Write-Host "is the fix for the Microsoft.App/environments service-association-link."
