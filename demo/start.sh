#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose build init
docker compose run --rm -T init
docker compose up -d --wait --wait-timeout 120 db clean receiver pull
