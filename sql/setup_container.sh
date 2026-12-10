#!/usr/bin/env bash
# Creates the throwaway PostgreSQL 17 test container (with pgvector), builds the database and runs the tests.
#   bash sql/setup_container.sh        (run from the engine-design folder)
# Remove it afterwards with:  docker rm -f sae-pg17
set -euo pipefail
export MSYS_NO_PATHCONV=1
C=sae-pg17
docker run -d --name $C -p 127.0.0.1:55432:5432 -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=sae postgres:17 >/dev/null
until docker exec $C pg_isready -U postgres -q; do sleep 1; done
docker exec $C bash -c "apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq postgresql-17-pgvector >/dev/null"
docker restart $C >/dev/null            # the package upgrade replaces server libraries; restart to load them
until docker exec $C pg_isready -U postgres -q; do sleep 1; done
(cd sql && bash rebuild.sh $C)
docker exec -i $C bash -s < tests/db_tests.sh
docker exec -i -e PGOPTIONS='-c role=sae_metrics -c sae.recon_days=7' $C psql -U postgres -d sae -q -tA -F' = ' < sql/05_reconciliation.sql
