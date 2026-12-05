#!/usr/bin/env bash
# ============================================================================
#  Private Endpoint latency reveal — run ON the client VM.
#  (A readable copy of the script cloud-init installs at
#   /usr/local/bin/lab-on-vm.sh — keep the two in sync if you edit.)
#
#  Usage: sudo lab-on-vm.sh <near-blob-fqdn> <far-blob-fqdn>
# ============================================================================
set -euo pipefail

NEAR="${1:?Pass the NEAR storage blob FQDN as arg 1}"
FAR="${2:?Pass the FAR storage blob FQDN as arg 2}"

line() { printf -- '-%.0s' {1..72}; echo; }

echo
line
echo "  STEP 1 - DNS: where do these FQDNs resolve?"
line
for fqdn in "$NEAR" "$FAR"; do
  echo "-> $fqdn"
  dig +noall +answer "$fqdn"
  echo
done
echo "Check both A records against the PE subnet: 10.20.2.0/24 (simple) or 10.30.1.0/24 (cross-region)."
echo

line
echo "  STEP 2 - Latency: mtr -T -P 443 (TCP SYN to the data plane)"
line
echo "-> NEAR storage ($NEAR)"
mtr -T -P 443 -c 20 --report --no-dns "$NEAR"
echo
echo "-> FAR storage ($FAR)"
mtr -T -P 443 -c 20 --report --no-dns "$FAR"
echo

line
echo "  READ THE RESULTS"
line
echo "Compare the Avg RTT and loss at each destination. Expect a lower RTT for NEAR storage."
echo "If either destination has no replies, the latency comparison is inconclusive."
