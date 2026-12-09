#!/usr/bin/env bash
# Add an arbiter to an existing replica set. Run this on the host that is the
# current primary. An arbiter votes but holds no data, so this uses rs.addArb
# rather than rs.add.
#
#   ./add-arbiter.sh bus-host.internal:27019
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 hostname:27019"
  exit 1
fi

primary="$(docker exec mongo mongosh --quiet --eval 'rs.isMaster().ismaster' 2>/dev/null || echo false)"
if [ "$primary" != "true" ]; then
  echo "This mongod is not the primary. Run this script on the primary host."
  exit 1
fi

docker exec mongo mongosh --quiet --eval "rs.addArb(\"$1\")"
echo "Added arbiter $1"
