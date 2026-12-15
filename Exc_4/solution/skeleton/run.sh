#!/bin/sh
# Builds the orderservice image and starts the database and the orderservice.
# Usage: ./run.sh                 (orderservice on http://localhost:3000)
#        APP_PORT=3001 ./run.sh   (if port 3000 is already in use)

# Exit if any command fails
set -e
cd "$(dirname "$0")"

APP_PORT="${APP_PORT:-3000}"
# load the database settings, e.g. PGPORT, the port PostgreSQL listens on
. ./debug.env

# build the orderservice image
docker build -t orderservice .

# remove containers of a previous run
# -v only removes anonymous volumes, the named volume exc4-db-data is kept
docker rm -f -v exc4-orderservice exc4-db >/dev/null 2>&1 || true

# network in which the containers reach each other by name
docker network inspect exc4-net >/dev/null 2>&1 || docker network create exc4-net

# start the database, the volume is created automatically if it is missing
docker run -d \
  --name exc4-db \
  --network exc4-net \
  --env-file debug.env \
  -p "127.0.0.1:${PGPORT}:${PGPORT}" \
  -v exc4-db-data:/var/lib/postgresql/18/docker \
  postgres:18

# wait until the database accepts TCP connections
echo "Waiting for database"
tries=0
until docker exec exc4-db pg_isready -q -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"; do
  tries=$((tries + 1))
  if [ "$tries" -ge 60 ]; then
    echo "Database did not become ready, see: docker logs exc4-db" >&2
    exit 1
  fi
  sleep 1
done

# start the orderservice, DB_HOST is the name of the database container
docker run -d \
  --name exc4-orderservice \
  --network exc4-net \
  --env-file debug.env \
  -e DB_HOST=exc4-db \
  -p "127.0.0.1:${APP_PORT}:3000" \
  orderservice

echo "Order System: http://localhost:${APP_PORT}"
