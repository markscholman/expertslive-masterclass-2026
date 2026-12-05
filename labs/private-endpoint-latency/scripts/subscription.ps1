# Dot-source in the driver scope so every Azure CLI call uses the same subscription.
$labAz = (Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$labSubscription = $env:AZURE_SUBSCRIPTION_ID
if (-not $labSubscription) {
    $labSubscription = & $labAz account show --query id -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $labSubscription) { throw 'Select an Azure subscription before running the lab.' }
}
function az { & $labAz @args --subscription $labSubscription }
