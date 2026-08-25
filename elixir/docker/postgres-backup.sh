#!/bin/sh
set -eu

umask 077

usage() {
  echo "usage: symphony-postgres-backup dump|list ARCHIVE_BASENAME | size" >&2
  exit 64
}

load_password() {
  if [ -z "${PGPASSWORD_FILE:-}" ] || [ ! -r "$PGPASSWORD_FILE" ]; then
    echo "Migration password file is not readable" >&2
    exit 1
  fi

  PGPASSWORD="$(cat "$PGPASSWORD_FILE")"

  if [ -z "$PGPASSWORD" ]; then
    echo "Migration password file is empty" >&2
    exit 1
  fi

  export PGPASSWORD
}

if [ "$#" -eq 1 ] && [ "$1" = size ]; then
  load_password
  exec psql \
    --no-password \
    --tuples-only \
    --no-align \
    --command='SELECT pg_database_size(current_database())'
fi

[ "$#" -eq 2 ] || usage

operation="$1"
archive_name="$2"

if ! printf '%s' "$archive_name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,126}$'; then
  echo "Archive must be a printable safe basename of at most 127 bytes" >&2
  exit 64
fi

archive_path="/backup/${archive_name}"

case "$operation" in
  dump)
    if [ ! -d /backup ] || [ ! -w /backup ]; then
      echo "/backup must be a writable mounted staging directory" >&2
      exit 1
    fi

    if [ -e "$archive_path" ]; then
      echo "Refusing to overwrite existing archive: ${archive_name}" >&2
      exit 1
    fi

    load_password
    # mktemp creates the partial exclusively inside the mounted staging
    # directory; predictable PID names must not be used for backup output.
    partial_path="$(mktemp "/backup/.${archive_name}.partial.XXXXXX")"
    trap 'rm -f "$partial_path"' EXIT HUP INT TERM

    pg_dump \
      --no-password \
      --format=custom \
      --file="$partial_path" \
      --dbname="$PGDATABASE"

    # GNU mv -n leaves the partial in place if another writer somehow created
    # the final name. Checking that the partial disappeared turns that race into
    # a failure without overwriting the earlier file.
    mv -n "$partial_path" "$archive_path"

    if [ -e "$partial_path" ]; then
      echo "Refusing to overwrite existing archive: ${archive_name}" >&2
      exit 1
    fi

    trap - EXIT HUP INT TERM
    ;;

  list)
    if [ ! -f "$archive_path" ] || [ ! -r "$archive_path" ]; then
      echo "Archive is not readable: ${archive_name}" >&2
      exit 1
    fi

    exec pg_restore --list "$archive_path"
    ;;

  *)
    usage
    ;;
esac
