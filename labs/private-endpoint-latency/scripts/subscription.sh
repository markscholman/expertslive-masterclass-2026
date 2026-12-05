# Sourced by the Lab 1 workstation drivers. Capture the target once per run.
lab_subscription="${AZURE_SUBSCRIPTION_ID:-$(command az account show --query id -o tsv)}"
[[ -n "$lab_subscription" ]] || { echo "Select an Azure subscription before running the lab." >&2; exit 1; }
az() { command az "$@" --subscription "$lab_subscription"; }
