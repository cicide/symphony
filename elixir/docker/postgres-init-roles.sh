#!/bin/sh
set -eu

# The official PostgreSQL image invokes this only while initializing a new
# PGDATA directory. The SQL is intentionally idempotent so an operator can also
# review and rerun it during an approved role repair without creating duplicates.

read_required_secret() {
  secret_name="$1"
  secret_file="$2"

  if [ -z "$secret_file" ] || [ ! -r "$secret_file" ]; then
    echo "Secret file for ${secret_name} is not readable: ${secret_file}" >&2
    exit 1
  fi

  secret_value="$(cat "$secret_file")"

  if [ -z "$secret_value" ]; then
    echo "Secret file for ${secret_name} is empty: ${secret_file}" >&2
    exit 1
  fi

  printf '%s' "$secret_value"
}

if ! printf '%s' "${SYMPHONY_MIGRATION_ROLE:-}" | grep -Eq '^[a-z_][a-z0-9_]{0,62}$'; then
  echo "SYMPHONY_MIGRATION_ROLE must be a lowercase PostgreSQL identifier of at most 63 bytes" >&2
  exit 1
fi

if ! printf '%s' "${SYMPHONY_APP_ROLE:-}" | grep -Eq '^[a-z_][a-z0-9_]{0,62}$'; then
  echo "SYMPHONY_APP_ROLE must be a lowercase PostgreSQL identifier of at most 63 bytes" >&2
  exit 1
fi

if [ "$SYMPHONY_MIGRATION_ROLE" = "$SYMPHONY_APP_ROLE" ] || \
   [ "$POSTGRES_USER" = "$SYMPHONY_MIGRATION_ROLE" ] || \
   [ "$POSTGRES_USER" = "$SYMPHONY_APP_ROLE" ]; then
  echo "Bootstrap, migration, and application PostgreSQL roles must be distinct" >&2
  exit 1
fi

export SYMPHONY_INIT_DATABASE="$POSTGRES_DB"
export SYMPHONY_INIT_MIGRATION_ROLE="$SYMPHONY_MIGRATION_ROLE"
export SYMPHONY_INIT_APP_ROLE="$SYMPHONY_APP_ROLE"
export SYMPHONY_INIT_MIGRATION_PASSWORD
export SYMPHONY_INIT_APP_PASSWORD

SYMPHONY_INIT_MIGRATION_PASSWORD="$(
  read_required_secret \
    SYMPHONY_MIGRATION_PASSWORD \
    "${SYMPHONY_MIGRATION_PASSWORD_FILE:-}"
)"
SYMPHONY_INIT_APP_PASSWORD="$(
  read_required_secret \
    SYMPHONY_APP_PASSWORD \
    "${SYMPHONY_APP_PASSWORD_FILE:-}"
)"

psql --set=ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'EOSQL'
\getenv database_name SYMPHONY_INIT_DATABASE
\getenv migration_role SYMPHONY_INIT_MIGRATION_ROLE
\getenv app_role SYMPHONY_INIT_APP_ROLE
\getenv migration_password SYMPHONY_INIT_MIGRATION_PASSWORD
\getenv app_password SYMPHONY_INIT_APP_PASSWORD

SELECT format(
  'CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD %L',
  :'migration_role',
  :'migration_password'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'migration_role')
\gexec

SELECT format(
  'CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD %L',
  :'app_role',
  :'app_password'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_role')
\gexec

ALTER ROLE :"migration_role"
  WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS
  PASSWORD :'migration_password';
ALTER ROLE :"app_role"
  WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS
  PASSWORD :'app_password';

REVOKE ALL PRIVILEGES ON DATABASE :"database_name" FROM PUBLIC;
REVOKE ALL PRIVILEGES ON DATABASE :"database_name" FROM :"migration_role";
REVOKE ALL PRIVILEGES ON DATABASE :"database_name" FROM :"app_role";
ALTER DATABASE :"database_name" OWNER TO :"migration_role";
GRANT CONNECT, CREATE, TEMPORARY ON DATABASE :"database_name" TO :"migration_role";
GRANT CONNECT ON DATABASE :"database_name" TO :"app_role";

REVOKE ALL PRIVILEGES ON SCHEMA public FROM PUBLIC;
REVOKE ALL PRIVILEGES ON SCHEMA public FROM :"app_role";
ALTER SCHEMA public OWNER TO :"migration_role";
GRANT USAGE, CREATE ON SCHEMA public TO :"migration_role";
GRANT USAGE ON SCHEMA public TO :"app_role";

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app_role";
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO :"app_role";
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, :"app_role";

-- Ecto creates its ledger after first-boot role initialization, so the final
-- migration revokes its default table grant. Preserve that boundary if this
-- idempotent script is later rerun as an explicitly approved role repair.
SELECT format(
  'REVOKE ALL PRIVILEGES ON TABLE %I.%I FROM PUBLIC, %I',
  'public',
  'schema_migrations',
  :'app_role'
)
WHERE to_regclass('public.schema_migrations') IS NOT NULL
\gexec

-- PostgreSQL has no GRANT ... ON ALL TYPES IN SCHEMA form. Grant every
-- existing independently privilege-bearing type explicitly, excluding
-- table/view row types and generated array types whose privileges follow their
-- underlying relation or element type. Standalone composite types are valid.
SELECT format(
  'GRANT USAGE ON TYPE %I.%I TO %I',
  namespace.nspname,
  type_entry.typname,
  :'app_role'
)
FROM pg_type AS type_entry
JOIN pg_namespace AS namespace ON namespace.oid = type_entry.typnamespace
LEFT JOIN pg_class AS relation ON relation.oid = type_entry.typrelid
WHERE namespace.nspname = 'public'
  AND type_entry.typisdefined
  AND type_entry.typelem = 0
  AND type_entry.typtype <> 'p'
  AND (type_entry.typrelid = 0 OR relation.relkind = 'c')
ORDER BY type_entry.oid
\gexec

ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_role" IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app_role";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_role" IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO :"app_role";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_role" IN SCHEMA public
  REVOKE USAGE ON TYPES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_role" IN SCHEMA public
  GRANT USAGE ON TYPES TO :"app_role";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_role" IN SCHEMA public
  REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
EOSQL

unset SYMPHONY_INIT_MIGRATION_PASSWORD SYMPHONY_INIT_APP_PASSWORD
