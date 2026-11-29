#!/usr/bin/env bash
# Initialise replica set rs0. Run this on the first host, after mongod is up
# on every member. Pass the same hostnames the data plane uses in mongodbUri.
#
#   ./init-replica-set.sh host-1.internal:27017 host-2.internal:27017
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 host1:27017 host2:27017 [host3:27017 ...]"
  exit 1
fi

members=""
i=0
for member in "$@"; do
  if [ -n "$members" ]; then
    members="${members}, "
  fi
  members="${members}{ _id: ${i}, host: \"${member}\" }"
  i=$((i + 1))
done

docker exec mongo mongosh --quiet --eval "
  rs.initiate({
    _id: 'rs0',
    members: [ ${members} ]
  })
"

echo "Waiting for a primary..."
for _ in $(seq 1 30); do
  state="$(docker exec mongo mongosh --quiet --eval 'rs.isMaster().ismaster' 2>/dev/null || echo false)"
  if [ "$state" = "true" ]; then
    echo "Replica set rs0 is ready"
    docker exec mongo mongosh --quiet --eval 'rs.status().members.map(m => ({name: m.name, state: m.stateStr}))'
    exit 0
  fi
  sleep 1
done

echo "No primary yet. Check: docker exec mongo mongosh --eval 'rs.status()'"
exit 1
