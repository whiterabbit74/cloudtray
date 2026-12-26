#!/usr/bin/env bash
# Removes the integration-test containers started by storage-up.sh (only cloudtray-it-*).
set -euo pipefail
names="$(docker ps -a --format '{{.Names}}' | grep '^cloudtray-it-' || true)"
if [[ -n "$names" ]]; then
  echo "$names" | xargs docker rm -f >/dev/null
  echo "removed: $(echo "$names" | tr '\n' ' ')" >&2
else
  echo "no cloudtray-it-* containers" >&2
fi
