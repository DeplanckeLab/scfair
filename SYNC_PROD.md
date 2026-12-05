# Syncing the production database from dev

The production database and search indexes are replaced by a copy of the dev database.
`sync_prod.sh`, at the root of the project, does it with only a short stop of the website.

You can replace prod with a copy of dev because all of scFAIR's data is imported from the
sources: there are no user accounts and nothing is entered by hand. Nothing needs to be
merged.

## How it works

1. **`pull` (about 40 minutes).** On prod, the dev database is dumped over ssh, restored
   as a second database, `scfair_production_new`, and new Elasticsearch indexes are built
   from it. The live database and the search aliases are not changed, so the site keeps
   running.
2. **`cutover` (short downtime).** The website is stopped and the databases are renamed:
   `scfair_production` becomes `scfair_production_old`, and `scfair_production_new` becomes
   `scfair_production`. The `datasets` and `ontology_terms` aliases are switched to the
   new indexes, and the website is restarted. The script prints how long the site was
   down.
3. **`cleanup` (a few days later).** The previous database and indexes are deleted. Until
   then, `rollback` goes back to them.

## Settings

The script reads its settings from the `.env` file next to `docker-compose.yaml`. A
variable set on the command line takes precedence.

| Variable | Used by | Default |
|---|---|---|
| `SYNC_DEV_HOST` | `pull`: ssh login of the dev host, e.g. `fdavid@biccsrv3.epfl.ch` | none (required) |
| `SYNC_DEV_DIR` | scfair checkout on the dev host | `/srv/scfair` |
| `SYNC_PROD_HOST` | `push` / `remote`: ssh login of the prod host (only if the dev host can reach prod) | none |
| `SYNC_PROD_DIR` | scfair checkout on the prod host | `/srv/scfair` |

The script takes the database names and the Postgres user from the `POSTGRES_DB`,
`POSTGRES_USER` and `RAILS_ENV` entries already in `.env`. If `POSTGRES_DB` is not set,
the live database is `scfair_production`, or `scfair_development` when `RAILS_ENV` is
`development`.

On prod, add to `.env`:

```
SYNC_DEV_HOST=fdavid@biccsrv3.epfl.ch
SYNC_DEV_DIR=/srv/scfair
```

## Procedure

All commands run on the prod host (`svvm0104.xaas.epfl.ch`), in the scfair checkout. The
dev host (`biccsrv3.epfl.ch`) cannot reach prod, but prod can reach dev, so prod pulls
the dump.

### Before you start

- **Dev data is final.** Wait until no parser, import or reindex is running on dev.
- **The code is pushed.** The new code is committed and pushed to GitHub, and dev has
  `sync_prod.sh` in `SYNC_DEV_DIR`.
- **Prod can reach dev.** `ssh $SYNC_DEV_HOST true` works from prod. A password prompt
  is fine.
- **Prod imports are paused.** Anything prod imports between the dump and the cutover is
  lost; the next `api_updates` run fetches it again.

### 1. Deploy the new code (no downtime)

```
git pull
docker compose build website
```

This doesn't touch the running website. Its process keeps the code it loaded at startup,
and the new image is used only when the container is recreated at cutover.

The new code and the new database go live together at cutover. The old code doesn't work
with the new schema, and the new code doesn't work with the old one.

### 2. Pull and prepare (about 40 minutes, no downtime)

Run this in `tmux` or `screen`, so that a dropped connection does not stop it:

```
./sync_prod.sh pull
```

At the end it prints `Ready. Run ./sync_prod.sh cutover`. Most of the time goes into
building the datasets index (about 3,200 datasets at about 1.3 per second).

Running `pull` again is safe: it drops the previous `scfair_production_new` and starts
over.

### 3. Cut over (short downtime)

```
./sync_prod.sh cutover
```

The website restart takes most of the downtime: `start.sh` runs `bundle install` and
`assets:precompile` again, and they have little left to do. In the test on dev, downtime
was 31 s, including an unneeded postgres restart that the script now avoids.

Then check the site, for example that the explore page lists datasets and that search
returns results.

### 4. Roll back, if needed

```
./sync_prod.sh rollback
```

This brings back the previous database and indexes. The new ones are kept, so running
`cutover` again switches back to them.

The website still runs the deployed code after a rollback. To serve the previous
database properly, also check out the previous code and run
`docker compose build website && docker compose up -d website`.

### 5. Clean up (a few days later)

```
./sync_prod.sh cleanup
```

This drops `scfair_production_old` and the previous indexes. A new sync can't start until
this has been done.

## Other ways to get the dump to prod

- **Copy the file by hand.** On dev, run `./sync_prod.sh dump`, which writes
  `scfair.dump`. Copy that file to prod, then run `./sync_prod.sh prepare scfair.dump`
  there. Continue with `cutover`.
- **From a host that reaches prod.** Run `./sync_prod.sh push` with `SYNC_PROD_HOST` set,
  then `./sync_prod.sh remote cutover`, `remote rollback` and `remote cleanup` from the
  same host.
  - If dev itself can't reach prod, run `push` from a machine that reaches both (a laptop
    with a copy of the script), with `SYNC_DEV_HOST` set too. The dump then streams
    through that machine without being stored on it.
  - `push` needs key-based ssh (no password prompt).

## Files

These files are created next to the script and ignored by git:

- `scfair.dump`: the dump, deleted after `pull`.
- `.sync_prod_state`: names of the new and previous indexes. `rollback` and `cleanup`
  need it.
- `sync_prod.log`: the log of `prepare` when it was started by `push`.
