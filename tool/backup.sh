#!/bin/sh
# Snapshot the public application tables into a new local backup. Storage
# object bytes and Supabase Auth are managed separately.
set -eu
umask 077
cd "$(dirname "$0")/../supabase"
root="$HOME/Documents/Mull backups"
mkdir -p "$root"
stage=$(mktemp -d "$root/.partial.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
tables='profiles friendships groups group_revs members expenses expense_shares settlements recurring_expenses recurring_shares notices push_tokens blocks reports poker_games poker_buyins poker_cashouts invite_links group_links_off invite_lookups seat_passes invite_emails nudges_sent email_optouts error_reports error_report_sources'

# A single SELECT gives every table the same database snapshot.
{
  echo 'select json_build_object('
  separator=''
  for table in $tables; do
    printf "%s'%s', (select coalesce(json_agg(t), '[]'::json) from public.%s t)" "$separator" "$table" "$table"
    separator=','
  done
  echo ') as snapshot;'
} > "$stage/query.sql"
supabase db query --linked -f "$stage/query.sql" > "$stage/response.json"
python3 - "$stage" $tables <<'PY'
import json
import sys
from pathlib import Path

stage = Path(sys.argv[1])
tables = sys.argv[2:]
with (stage / "response.json").open() as stream:
    snapshot = json.load(stream)["rows"][0]["snapshot"]
if set(snapshot) != set(tables):
    raise SystemExit("Incomplete backup")
for table in tables:
    rows = snapshot[table]
    if not isinstance(rows, list):
        raise SystemExit(f"Invalid rows for {table}")
    with (stage / f"{table}.json").open("w") as stream:
        json.dump(rows, stream)
    print(f"{table}: {len(rows)} rows")
PY
rm "$stage/query.sql" "$stage/response.json"
# The bills themselves, best effort: the tables are the record, the photos
# are what people attached to it.
if supabase storage cp -r ss:///receipts "$stage/receipts" --linked --experimental >/dev/null 2>&1; then
  echo "receipts: $(find "$stage/receipts" -type f | wc -l | tr -d ' ') files"
else
  echo "receipts: not copied (supabase storage cp failed; tables are saved)"
fi
dest="$root/$(date +%Y-%m-%d-%H%M%S)-${stage##*.}"
mv "$stage" "$dest"
find "$root" -mindepth 1 -maxdepth 1 -type d -name '20[0-9][0-9]-*' -mtime +30 -exec rm -rf {} +
echo "Saved to $dest"
