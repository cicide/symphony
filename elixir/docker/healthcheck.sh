#!/bin/sh
set -eu

health_url="http://127.0.0.1:${SYMPHONY_PORT:-4000}${SYMPHONY_HEALTHCHECK_PATH:-/healthz}"
exec curl --fail --silent --show-error --max-time 3 "$health_url" >/dev/null
