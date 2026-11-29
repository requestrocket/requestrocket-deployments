#!/usr/bin/env bash
# Add a mongod to an existing replica set. Run this on the host that is the
# current primary.
#
#   ./add-member.sh host-3.internal:27017
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 hostname:27017"
  exit 1
fi

primary="$(docker exec mongo mongosh --quiet --eval 'rs.isMaster().ismaster' 2>/dev/null || echo false)"
if [ "$primary" != "true" ]; then
  echo "This mongod is not the primary. Run this script on the primary host."
  exit 1
fi

docker exec mongo mongosh --quiet --eval "rs.add(\"$1\")"
echo "Added $1"
