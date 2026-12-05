#!/usr/bin/env bash
# ============================================================================
#  Tear down the AI Foundry landing-zone lab — IN THE CORRECT ORDER.
#
#  *** THE ORDER MATTERS. ***
#  The Standard Agent places a service-association-link (SAL) on the delegated
#  agent subnet (Microsoft.App/environments). While the Foundry resource exists
#  — including in its SOFT-DELETED state — that SAL blocks deletion of the
#  subnet and therefore the spoke VNet. MS Learn is explicit:
#
#    "Before deleting the virtual network, delete AND PURGE your Foundry resource."
#
#  So this script:
#    1. deletes the nested projects, then the Foundry account (soft delete)
#    2. PURGES it (removes the soft-deleted resource, releasing the SAL)
#    3. only THEN deletes the resource group (VNet, firewall, PEs, data, etc.)
#
#  If you skip the purge, the RG delete hangs on the spoke VNet with:
#    "Subnet requires ... delegation(s) [Microsoft.App/environments] to
#     reference service association link .../legionservicelink."
#
#  Usage:
#    RG=rg-ai-foundry-lz-lab ./cleanup.sh    # prompts for confirmation
#    CONFIRM=1 ./cleanup.sh                  # no prompt (scripted)
# ============================================================================
set -euo pipefail

RG="${RG:-rg-ai-foundry-lz-lab}"

command -v az >/dev/null || { echo "ERROR: Azure CLI (az) not found." >&2; exit 1; }
az account show >/dev/null 2>&1 || { echo "ERROR: Not logged in. Run: az login" >&2; exit 1; }

exists="$(az group exists -n "$RG")"
if [[ "$exists" == false ]]; then
  echo "Group '$RG' is already absent."
  exit 0
fi
[[ "$exists" == true ]] || { echo "Could not verify '$RG'." >&2; exit 1; }

echo "This will DELETE + PURGE the Foundry resource, then delete resource group: $RG"
az resource list -g "$RG" --query "[].{name:name, type:type}" -o table || true

if [[ "${CONFIRM:-}" != "1" ]]; then
  read -r -p "Type the resource group name to confirm teardown: " ANSWER
  [[ "$ANSWER" == "$RG" ]] || { echo "Name mismatch. Aborting."; exit 1; }
fi

# ---- 1) Find the Foundry (Cognitive Services AIServices) account(s) -------
# Use a while-read loop instead of `mapfile` (bash 3.2 on stock macOS lacks it).
echo "Locating Foundry account(s) in '$RG'..."
accounts="$(az cognitiveservices account list -g "$RG" --query "[?kind=='AIServices'].[name,location]" -o tsv)"
while IFS=$'\t' read -r acct LOC; do
  [[ -n "$acct" ]] || continue
  projects="$(az cognitiveservices account project list -g "$RG" -n "$acct" --query '[].name' -o tsv)"
  while IFS= read -r project; do
    [[ -n "$project" ]] || continue
    project="${project##*/}"
    echo "Deleting project '$project' from '$acct'..."
    az cognitiveservices account project delete -g "$RG" -n "$acct" --project-name "$project" -o none
  done <<< "$projects"
  echo "Deleting Foundry account '$acct' (soft delete)..."
  az cognitiveservices account delete -g "$RG" -n "$acct" -o none

  echo "Purging Foundry account '$acct' (removes the soft-deleted copy + its subnet SAL)..."
  # Purge requires the original location; retry a few times since the soft-deleted
  # record can take a moment to become purgeable.
  purged=false
  for attempt in 1 2 3 4 5 6; do
    if az cognitiveservices account purge -g "$RG" -n "$acct" -l "$LOC" -o none 2>/dev/null; then
      purged=true
      echo "  purged '$acct'."
      break
    fi
    echo "  (not purgeable yet — retrying in 15s, attempt $attempt/6)"
    sleep 15
  done
  [[ "$purged" == true ]] || { echo "Purge failed for $acct in $RG" >&2; exit 1; }
done <<< "$accounts"

# Recover a previous interrupted teardown using only this group's deleted accounts.
deleted="$(az cognitiveservices account list-deleted --query '[].[id,location,name]' -o tsv)"
while IFS=$'\t' read -r id loc name; do
  [[ -n "$id" && "${id%/*}" == */resourceGroups/"$RG"/deletedAccounts ]] || continue
  az cognitiveservices account purge -g "$RG" -l "$loc" -n "$name" -o none
done <<< "$deleted"

# ---- 3) NOW delete the resource group (VNet, firewall, PEs, data, etc.) ----
echo "Deleting resource group '$RG' (the SAL is released, so the spoke VNet can go)..."
az group delete -n "$RG" --yes --no-wait
echo "Delete started (background). Verify later with: az group show -n $RG"
echo
echo "If the RG delete ever hangs on the spoke VNet, re-run this script — step 2"
echo "(purge) is the fix for the Microsoft.App/environments service-association-link."
