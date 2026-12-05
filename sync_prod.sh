#!/usr/bin/env bash
# Replaces the production database and search indexes with a copy of the dev database,
# with only a short stop of the website (the cutover step).
#
#   See SYNC_PROD.md for the procedure. In short, on the prod host, in its scfair checkout,
#   after deploying the new code (git pull && docker compose build website):
#     ./sync_prod.sh pull       # dev DB over ssh -> <db>_new, new ES indexes, assets (~40 min, live site untouched)
#     ./sync_prod.sh cutover    # downtime: stop website, swap DBs and ES aliases, start website
#     ./sync_prod.sh rollback   # if needed: back to the previous DB and indexes
#     ./sync_prod.sh cleanup    # a few days later: drop the previous DB and indexes
#
#   Other commands: dump [file|-] (on dev), prepare <file> (on prod), push and
#   remote cutover|rollback|cleanup (from a host that reaches prod).
#
#   Settings, in .env (or the environment, which takes precedence):
#     SYNC_DEV_HOST   user@devhost, for pull / push      SYNC_DEV_DIR   dev checkout (default /srv/scfair)
#     SYNC_PROD_HOST  user@prodhost, for push / remote   SYNC_PROD_DIR  prod checkout (default /srv/scfair)
#
# The live DB and aliases change only at cutover. Everything prod parses between the dump
# and the cutover is lost (the next api_updates fetches it again).
set -euo pipefail
cd "$(dirname "$0")"

# POSTGRES_DB / POSTGRES_USER as in .env (database.yml defaults otherwise).
env_value() { grep -E "^$1=" .env 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"'"'" || true; }
DB_USER=$(env_value POSTGRES_USER); DB_USER=${DB_USER:-postgres}
RAILS_ENV_VALUE=$(env_value RAILS_ENV); RAILS_ENV_VALUE=${RAILS_ENV:-${RAILS_ENV_VALUE:-production}}
if [ "$RAILS_ENV_VALUE" = "development" ]; then DEFAULT_DB=scfair_development; else DEFAULT_DB=scfair_production; fi
PROD_DB=${PROD_DB:-$(env_value POSTGRES_DB)}; PROD_DB=${PROD_DB:-$DEFAULT_DB}
NEW_DB="${PROD_DB}_new"
OLD_DB="${PROD_DB}_old"
DEV_DB=${DEV_DB:-scfair_development}
STATE=.sync_prod_state
setting() { local v=${!1:-}; [ -n "$v" ] || v=$(env_value "$1"); echo "${v:-$2}"; }
DEV_HOST=$(setting SYNC_DEV_HOST "")
DEV_DIR=$(setting SYNC_DEV_DIR /srv/scfair)
PROD_HOST=$(setting SYNC_PROD_HOST "")
PROD_DIR=$(setting SYNC_PROD_DIR /srv/scfair)

log() { echo "[$(date '+%H:%M:%S')] $*" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }
psql_c() { docker compose exec -T postgres psql -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 -qAt -c "$1"; }
db_exists() { [ "$(psql_c "SELECT 1 FROM pg_database WHERE datname = '$1'")" = "1" ]; }
es() { docker compose exec -T elasticsearch curl -sS -f "$@"; }
alias_indices() { es "http://localhost:9200/_cat/aliases/$1?h=index" | tr -d ' ' | grep -v '^$' || true; }
terminate() { psql_c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$1' AND pid <> pg_backend_pid()" >/dev/null; }

# Moves alias $1 from its current indices to $2, in one atomic update.
swap_alias() {
  local alias=$1 target=$2 actions="" idx
  for idx in $(alias_indices "$alias"); do
    actions+="{\"remove\":{\"index\":\"$idx\",\"alias\":\"$alias\"}},"
  done
  actions+="{\"add\":{\"index\":\"$target\",\"alias\":\"$alias\"}}"
  es -XPOST "http://localhost:9200/_aliases" -H 'Content-Type: application/json' -d "{\"actions\":[$actions]}" >/dev/null
  log "alias $alias -> $target"
}

cmd_dump() {
  local file=${1:-scfair.dump}
  if [ "$file" = "-" ]; then  # to stdout (push through another machine)
    docker compose exec -T postgres pg_dump -U "$DB_USER" -Fc "$DEV_DB"
    return
  fi
  log "Dumping $DEV_DB to $file"
  docker compose exec -T postgres pg_dump -U "$DB_USER" -Fc "$DEV_DB" > "$file"
  log "Done: $(du -h "$file" | cut -f1). Copy it to the prod host, then run: ./sync_prod.sh prepare $(basename "$file")"
}

cmd_prepare() {
  local file=${1:?usage: prepare <dump file>}
  [ -f "$file" ] || die "$file not found"
  db_exists "$PROD_DB" || die "live database $PROD_DB not found (set PROD_DB)"
  db_exists "$OLD_DB" && die "$OLD_DB exists: run cleanup (or rollback) of the previous sync first"
  [ -f "$STATE" ] && grep -q '^CUTOVER_DONE=1' "$STATE" && die "$STATE is from a finished sync: run cleanup first"

  if db_exists "$NEW_DB"; then
    log "Dropping leftover $NEW_DB"
    terminate "$NEW_DB"
    psql_c "DROP DATABASE \"$NEW_DB\""
  fi

  log "Restoring $file into $NEW_DB (the live $PROD_DB is not touched)"
  psql_c "CREATE DATABASE \"$NEW_DB\""
  docker compose cp "$file" postgres:/tmp/scfair_sync.dump
  docker compose exec -T postgres pg_restore -U "$DB_USER" -d "$NEW_DB" -j 4 --no-owner --no-acl /tmp/scfair_sync.dump
  docker compose exec -T postgres rm -f /tmp/scfair_sync.dump

  local stamp; stamp=$(date -u +%Y%m%d%H%M%S)
  local ds_index="datasets-$stamp" ot_index="ontology_terms-$stamp"
  local run=(docker compose run --rm --no-deps -T -e POSTGRES_DB="$NEW_DB" -e SWAP=0 website)

  log "Building ontology_terms index $ot_index from $NEW_DB"
  "${run[@]}" env INDEX_NAME="$ot_index" bin/rails search:index_ontology_terms
  log "Building datasets index $ds_index from $NEW_DB"
  "${run[@]}" env INDEX_NAME="$ds_index" bin/rails search:index_datasets

  log "Precompiling assets (start.sh then has little left to do at cutover)"
  "${run[@]}" bin/rails assets:precompile >/dev/null

  cat > "$STATE" <<EOF
NEW_DS_INDEX=$ds_index
NEW_OT_INDEX=$ot_index
EOF
  log "Ready. Run ./sync_prod.sh cutover"
}

need_host() { [ -n "${PROD_HOST:-}" ] || die "set SYNC_PROD_HOST=user@host (and SYNC_PROD_DIR if not /srv/scfair) in .env"; }
on_prod() { ssh -o BatchMode=yes "$PROD_HOST" "cd '$PROD_DIR' && $1"; }

# Dev DB streamed into the prod checkout over ssh, then prepare runs on prod in the
# background (it takes ~40 min; a dropped ssh connection does not stop it) and its log
# is followed here.
cmd_push() {
  need_host
  on_prod "test -x sync_prod.sh && grep -q INDEX_NAME src/lib/tasks/search.rake" \
    || die "$PROD_HOST:$PROD_DIR does not have the new code: git pull && docker compose build website there first"
  on_prod "test -f .sync_prod_state && grep -q '^CUTOVER_DONE=1' .sync_prod_state" \
    && die "the previous sync on prod is not cleaned up: ./sync_prod.sh remote cleanup (or rollback)"

  local dump_cmd=(./sync_prod.sh dump -)
  if [ -n "${DEV_HOST:-}" ]; then
    ssh -o BatchMode=yes "$DEV_HOST" "test -x '$DEV_DIR/sync_prod.sh'" || die "no $DEV_DIR/sync_prod.sh on $DEV_HOST (set SYNC_DEV_DIR)"
    dump_cmd=(ssh -o BatchMode=yes "$DEV_HOST" "cd '$DEV_DIR' && ./sync_prod.sh dump -")
  fi
  log "Streaming the dev DB ${DEV_HOST:+from $DEV_HOST }to $PROD_HOST:$PROD_DIR/scfair.dump"
  "${dump_cmd[@]}" \
    | ssh -o BatchMode=yes "$PROD_HOST" "cat > '$PROD_DIR/scfair.dump.part' && mv '$PROD_DIR/scfair.dump.part' '$PROD_DIR/scfair.dump'"
  log "Copied ($(on_prod "du -h scfair.dump | cut -f1"))"

  log "Starting prepare on prod (log: $PROD_DIR/sync_prod.log)"
  local pid
  pid=$(on_prod "nohup ./sync_prod.sh prepare scfair.dump > sync_prod.log 2>&1 < /dev/null & echo \$!")
  on_prod "tail -n +1 -f --pid=$pid sync_prod.log" || true
  if on_prod "grep -q 'Ready. Run' sync_prod.log"; then
    on_prod "rm -f scfair.dump"
    log "Prod is ready: ./sync_prod.sh remote cutover"
  else
    die "prepare did not finish (see $PROD_HOST:$PROD_DIR/sync_prod.log); if only the connection dropped, it may still be running there"
  fi
}

# Run on prod: dev DB streamed from DEV_HOST over ssh, then prepare.
cmd_pull() {
  [ -n "${DEV_HOST:-}" ] || die "set SYNC_DEV_HOST=user@devhost (and SYNC_DEV_DIR if not /srv/scfair) in .env"
  [ -f "$STATE" ] && grep -q '^CUTOVER_DONE=1' "$STATE" && die "$STATE is from a finished sync: run cleanup (or rollback) first"
  docker compose ps --status running --services | grep -qx postgres || die "run this in the prod scfair checkout (postgres service not running here)"

  log "Streaming the dev DB from $DEV_HOST:$DEV_DIR to scfair.dump"
  ssh "$DEV_HOST" "cd '$DEV_DIR' && ./sync_prod.sh dump -" > scfair.dump.part
  [ "$(head -c 5 scfair.dump.part)" = "PGDMP" ] || die "the dump from $DEV_HOST is not a PostgreSQL dump (see scfair.dump.part)"
  mv scfair.dump.part scfair.dump
  log "Copied ($(du -h scfair.dump | cut -f1))"

  cmd_prepare scfair.dump
  rm -f scfair.dump
}

cmd_remote() {
  need_host
  case "${1:-}" in
    cutover|rollback|cleanup) ssh -t "$PROD_HOST" "cd '$PROD_DIR' && ./sync_prod.sh $1" ;;
    *) die "usage: remote cutover|rollback|cleanup" ;;
  esac
}

wait_for_website() {
  local port; port=$(docker compose port website 3000 | cut -d: -f2)
  for _ in $(seq 1 120); do
    if curl -sf -o /dev/null "http://localhost:$port/"; then log "Website up on port $port"; return 0; fi
    sleep 2
  done
  echo "WARNING: website not answering after 4 minutes: check docker compose logs website" >&2
}

cmd_cutover() {
  [ -f "$STATE" ] || die "no $STATE: run prepare first"
  # shellcheck disable=SC1090
  source "$STATE"
  [ "${CUTOVER_DONE:-0}" = "1" ] && die "cutover already done"
  db_exists "$NEW_DB" || die "$NEW_DB not found: run prepare first"
  db_exists "$OLD_DB" && die "$OLD_DB exists: run cleanup first"
  es "http://localhost:9200/$NEW_DS_INDEX" -o /dev/null || die "index $NEW_DS_INDEX not found"
  es "http://localhost:9200/$NEW_OT_INDEX" -o /dev/null || die "index $NEW_OT_INDEX not found"

  # Recorded for rollback / cleanup.
  { echo "OLD_DS_INDICES=\"$(alias_indices datasets | tr '\n' ' ')\""
    echo "OLD_OT_INDICES=\"$(alias_indices ontology_terms | tr '\n' ' ')\""; } >> "$STATE"

  local start=$SECONDS
  log "Stopping website (downtime starts)"
  docker compose stop website
  terminate "$PROD_DB"
  terminate "$NEW_DB"
  psql_c "ALTER DATABASE \"$PROD_DB\" RENAME TO \"$OLD_DB\""
  psql_c "ALTER DATABASE \"$NEW_DB\" RENAME TO \"$PROD_DB\""
  log "Databases: $PROD_DB -> $OLD_DB, $NEW_DB -> $PROD_DB"
  swap_alias datasets "$NEW_DS_INDEX"
  swap_alias ontology_terms "$NEW_OT_INDEX"
  echo "CUTOVER_DONE=1" >> "$STATE"
  docker compose up -d --no-deps website
  wait_for_website
  log "Cutover done, downtime $((SECONDS - start))s. Previous data kept: $OLD_DB and indices in $STATE (rollback / cleanup)"
}

cmd_rollback() {
  [ -f "$STATE" ] || die "no $STATE"
  # shellcheck disable=SC1090
  source "$STATE"
  [ "${CUTOVER_DONE:-0}" = "1" ] || die "no cutover to roll back"
  db_exists "$OLD_DB" || die "$OLD_DB not found"
  local old_ds old_ot
  old_ds=$(echo "$OLD_DS_INDICES" | awk '{print $1}')
  old_ot=$(echo "$OLD_OT_INDICES" | awk '{print $1}')

  log "Stopping website"
  docker compose stop website
  terminate "$PROD_DB"
  psql_c "ALTER DATABASE \"$PROD_DB\" RENAME TO \"$NEW_DB\""
  psql_c "ALTER DATABASE \"$OLD_DB\" RENAME TO \"$PROD_DB\""
  [ -n "$old_ds" ] && swap_alias datasets "$old_ds"
  [ -n "$old_ot" ] && swap_alias ontology_terms "$old_ot"
  sed -i '/^CUTOVER_DONE=/d; /^OLD_/d' "$STATE"
  echo "WARNING: the website runs the deployed code on the previous DB: check out the previous code and rebuild if the schema differs" >&2
  docker compose up -d --no-deps website
  wait_for_website
  log "Rolled back. $NEW_DB is kept: ./sync_prod.sh cutover switches to it again"
}

cmd_cleanup() {
  [ -f "$STATE" ] || die "no $STATE"
  # shellcheck disable=SC1090
  source "$STATE"
  [ "${CUTOVER_DONE:-0}" = "1" ] || die "no finished cutover: nothing to clean up"
  local idx
  for idx in $OLD_DS_INDICES $OLD_OT_INDICES; do
    log "Deleting index $idx"
    es -XDELETE "http://localhost:9200/$idx" >/dev/null || echo "WARNING: could not delete $idx" >&2
  done
  if db_exists "$OLD_DB"; then
    log "Dropping $OLD_DB"
    terminate "$OLD_DB"
    psql_c "DROP DATABASE \"$OLD_DB\""
  fi
  rm -f "$STATE"
  log "Cleaned up"
}

case "${1:-}" in
  pull)     cmd_pull ;;
  push)     cmd_push ;;
  remote)   shift; cmd_remote "$@" ;;
  dump)     shift; cmd_dump "$@" ;;
  prepare)  shift; cmd_prepare "$@" ;;
  cutover)  cmd_cutover ;;
  rollback) cmd_rollback ;;
  cleanup)  cmd_cleanup ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d'; echo "See SYNC_PROD.md"; exit 1 ;;
esac
