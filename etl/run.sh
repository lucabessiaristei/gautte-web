#!/usr/bin/env bash

# Exit on error, on undefined variable, and on any failure inside a pipeline.
set -euo pipefail

ZIP_URL="https://www.gtt.to.it/open_data/gtt_gtfs.zip"

# Absolute path of this script's directory, so the script works
# regardless of the current working directory it is launched from.
ETL_DIR="$(cd "$(dirname "$0")" && pwd)"

# Local dev convenience: load DB credentials if present. Not used in CI, which
# injects DATABASE_URL directly as a workflow env var from GitHub Secrets.
if [ -f "$ETL_DIR/../secret.local/.env" ]; then
  set -a
  source "$ETL_DIR/../secret.local/.env"
  set +a
fi

# Temporary workspace, deleted on exit whether the script succeeds or fails.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fail early with a clear message instead of a cryptic psql error later.
if [ -z "${DATABASE_URL:-}" ]; then
  echo "DATABASE_URL not set"
  exit 1
fi

# progress-bar on terminal only
if [ -t 1 ]; then
  CURL_OUTPUT="--progress-bar"
else
  CURL_OUTPUT="--silent"
fi

# -f fails on HTTP errors (404 etc), -L follows redirects,
# --retry survives transient network failures.
fetch_zip() {
  echo "Downloading feed from $1"
  curl -fL --connect-timeout 20 --max-time 300 --retry 2 --retry-delay 10 \
    --show-error $CURL_OUTPUT -o "$WORK/gtfs.zip" "$1"
}

# Since 24 Oct 2026 GTT drops connections from GitHub runner IP ranges. The GTT RT
# collector add-on on the home server mirrors the zip (byte for byte, so the sha256
# check below still works) to GTFS_MIRROR_URL, together with a status file it rewrites
# on every hourly check. A mirror not checked for 12h means the collector is down: try
# GTT directly, and fall back to the stale copy only if that fails too.
if [ -n "${GTFS_MIRROR_URL:-}" ]; then
  MIRROR_AGE_H="$(curl -fsS --max-time 30 "$GTFS_MIRROR_URL/gtt_gtfs.json" \
    | jq -r '(now - (.checked_at | fromdateiso8601)) / 3600 | floor')" || MIRROR_AGE_H=""
  if [ -n "$MIRROR_AGE_H" ] && [ "$MIRROR_AGE_H" -le 12 ]; then
    echo "Mirror last checked ${MIRROR_AGE_H}h ago"
    fetch_zip "$GTFS_MIRROR_URL/gtt_gtfs.zip"
  else
    echo "::warning::GTFS mirror last checked ${MIRROR_AGE_H:-?}h ago, trying GTT directly"
    fetch_zip "$ZIP_URL" || fetch_zip "$GTFS_MIRROR_URL/gtt_gtfs.zip"
  fi
else
  fetch_zip "$ZIP_URL"
fi
ls -lh "$WORK/gtfs.zip"

# Change detection: hash the zip and compare with the last successful import.
# More reliable than trusting Last-Modified headers from the GTT server.
NEW_SHA="$(sha256sum "$WORK/gtfs.zip" | cut -d' ' -f1)"
OLD_SHA="$(psql "$DATABASE_URL" -tAc "
  select coalesce(zip_sha256, '')
  from public.gtfs_import_log
  where status = 'ok'
  order by started_at desc
  limit 1
")"

# Nothing new published: skip the whole load and the write lock it implies.
if [ "$NEW_SHA" = "$OLD_SHA" ]; then
  echo "Feed unchanged, nothing to do"
  exit 0
fi

unzip -o -q "$WORK/gtfs.zip" -d "$WORK/data"

# psql resolves \copy paths relative to the client's working directory,
# so load.sql can reference the .txt files by plain filename.
cd "$WORK/data"

echo "Extracted files:"
ls -lh *.txt | awk '{print "  " $9 " " $5}'

# COPY assumes UTF-8. A latin-1 feed would silently corrupt accented names.
ENC="$(file -b --mime-encoding stops.txt)"
case "$ENC" in
  *utf-8*|*us-ascii*) ;;
  *) echo "Unexpected encoding: $ENC"; exit 1 ;;
esac

HEADERS_FILE="$ETL_DIR/headers.expected.txt"
if [ ! -f "$HEADERS_FILE" ]; then
  echo "Missing $HEADERS_FILE"
  exit 1
fi

# COPY maps columns by position, not by name. If GTT reorders or adds a
# column, data would load into the wrong fields without raising an error.
# This turns that silent corruption into a hard failure.
echo "Validating headers"
while IFS='|' read -r fname expected; do
  [ -z "$fname" ] && continue
  # Strip CRLF line endings and a possible UTF-8 BOM before comparing.
  actual="$(head -n1 "$fname" | tr -d '\r' | sed 's/^\xEF\xBB\xBF//')"
  if [ "$actual" != "$expected" ]; then
    echo "HEADER MISMATCH in $fname"
    echo "  expected: $expected"
    echo "  actual:   $actual"
    exit 1
  fi
done < "$HEADERS_FILE"

# GTT's own version string, 6th field of the single data row in feed_info.txt.
FEED_VERSION="$(sed -n '2p' feed_info.txt | tr -d '"\r' | cut -d',' -f6)"

# Log the attempt before loading. Status defaults to 'running': if the load
# fails, the row stays 'running' and the next run ignores it and retries.
LOG_ID="$(psql "$DATABASE_URL" -qtAc "
  insert into public.gtfs_import_log (zip_sha256, feed_version)
  values ('$NEW_SHA', '$FEED_VERSION') returning id
")"

# Everything in load.sql runs in one transaction: either all tables are
# replaced, or none are. The app never sees a half-loaded database.
echo "Loading feed_version=$FEED_VERSION (log id $LOG_ID)"
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f "$ETL_DIR/sql/load.sql"

# Only now is this hash recorded as successfully imported.
psql "$DATABASE_URL" -c "
  update public.gtfs_import_log
  set status = 'ok', finished_at = now()
  where id = $LOG_ID
"

# In CI, hand the import details to the workflow step that commits the sync history.
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "feed_version=$FEED_VERSION"
    echo "zip_sha256=$NEW_SHA"
  } >> "$GITHUB_OUTPUT"
fi

echo "Done"