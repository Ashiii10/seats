#!/usr/bin/env bash
# Rebuilds the test database from scratch: schema -> DB roles -> system seed -> sample seed.
set -euo pipefail
C=${1:-sae-pg17}
export MSYS_NO_PATHCONV=1
docker exec $C psql -U postgres -q -c "DROP DATABASE IF EXISTS sae" -c "CREATE DATABASE sae"
docker exec $C psql -U postgres -q -c "DO \$\$ DECLARE r text; BEGIN FOR r IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'sae\_%' LOOP EXECUTE format('DROP ROLE %I', r); END LOOP; END \$\$"
P="docker exec -i $C psql -U postgres -d sae -q -v ON_ERROR_STOP=1"
$P < 01_schema.sql
$P < 02_db_roles.sql
$P < 03_seed_system.sql >/dev/null
docker exec -i -e PGOPTIONS='-c sae.env=dev' $C psql -U postgres -d sae -q -v ON_ERROR_STOP=1 < 04_seed_sample.sql >/dev/null
echo "rebuild OK"
