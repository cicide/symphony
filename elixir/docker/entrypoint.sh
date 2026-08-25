#!/bin/sh
set -eu

umask 077

load_secret_file() {
  secret_name="$1"
  secret_file="$2"

  if [ -z "$secret_file" ]; then
    return 0
  fi

  if printenv "$secret_name" >/dev/null 2>&1; then
    echo "Set only ${secret_name}_FILE; ${secret_name} and ${secret_name}_FILE cannot both be present" >&2
    exit 1
  fi

  if [ ! -f "$secret_file" ] || [ ! -r "$secret_file" ]; then
    echo "Secret file for ${secret_name} is not readable: ${secret_file}" >&2
    exit 1
  fi

  secret_value="$(cat "$secret_file")"

  if [ -z "$secret_value" ]; then
    echo "Secret file for ${secret_name} is empty: ${secret_file}" >&2
    exit 1
  fi

  export "${secret_name}=${secret_value}"
  unset secret_value
}

# Compose supplies only *_FILE variables. Direct values remain supported for
# non-deployment developer invocations, but ambiguous direct-plus-file input is
# rejected before any application code starts.
load_secret_file DATABASE_URL "${DATABASE_URL_FILE:-}"
load_secret_file LINEAR_API_KEY "${LINEAR_API_KEY_FILE:-}"
load_secret_file GITHUB_APP_PRIVATE_KEY "${GITHUB_APP_PRIVATE_KEY_FILE:-}"
load_secret_file SLACK_WEBHOOK_URL "${SLACK_WEBHOOK_URL_FILE:-}"
load_secret_file SYMPHONY_OPERATOR_PASSWORD "${SYMPHONY_OPERATOR_PASSWORD_FILE:-}"
load_secret_file SYMPHONY_SECRET_KEY_BASE "${SYMPHONY_SECRET_KEY_BASE_FILE:-}"

if [ "$#" -gt 0 ]; then
  exec "$@"
fi

if [ -z "${DATABASE_URL:-}" ]; then
  echo "DATABASE_URL or DATABASE_URL_FILE is required" >&2
  exit 1
fi

if [ "${SYMPHONY_RUNTIME_MODE:-control_plane}" = "control_plane" ]; then
  mkdir -p "${SYMPHONY_LOGS_ROOT}"
  exec mix run --no-halt
fi

if [ "${SYMPHONY_RUNTIME_MODE:-}" = "maintenance" ]; then
  echo "Maintenance mode requires an explicit mix run --no-start command" >&2
  exit 64
fi

mkdir -p "${SYMPHONY_LOGS_ROOT}"

if [ ! -r "${SYMPHONY_WORKFLOW_FILE}" ]; then
  echo "Workflow file is not readable: ${SYMPHONY_WORKFLOW_FILE}" >&2
  exit 1
fi

exec mix run --no-start -e 'SymphonyElixir.CLI.main(System.argv())' -- \
  --i-understand-that-this-will-be-running-without-the-usual-guardrails \
  --logs-root "${SYMPHONY_LOGS_ROOT}" \
  --port "${SYMPHONY_PORT}" \
  "${SYMPHONY_WORKFLOW_FILE}"
