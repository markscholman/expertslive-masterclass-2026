#!/usr/bin/env bash
# Run on the jump VM. The expected subnet is snet-pe in main.bicep.
set -eu
if [[ $# == 0 ]]; then
  echo "Usage: $0 <fqdn> [<fqdn> ...]" >&2
  exit 1
fi
status=0
for fqdn in "$@"; do
  addresses="$(getent ahostsv4 "$fqdn" | awk '{print $1}' | sort -u)"
  if [[ -z "$addresses" ]]; then
    echo "$fqdn: no IPv4 answer"
    status=1
    continue
  fi
  while read -r address; do
    echo "$fqdn $address"
    [[ "$address" == 192.168.1.* ]] || status=1
  done <<< "$addresses"
done
exit "$status"
