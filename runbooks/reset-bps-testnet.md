# Reset blockchain-postgres-sync (BPS), testnet

**Purpose:** drop the BPS index and rebuild it from block 1 after a **re-genesis**,
when the database still describes a dead chain. For a plain outage or node restart
(no re-genesis) do **not** drop anything. Use [Restart only](#restart-only-no-re-genesis).

**Status:** rewritten 2026-12-02 against the BPS code (ECO-2118; first draft 2026-10-01, TESTNET-FINAL-PLAN
Task 4.1) and executed end to end on a scratch copy on 2026-12-11 (see
[Scratch-copy rehearsal](#scratch-copy-rehearsal)). It has not been run on the VPS. Each destructive
command is marked ⛔ and needs a fresh operator go-ahead at the moment it runs.

**Linked from:** `RELAUNCH-20260904.md` section 10.

## What was verified (and where the plan draft was wrong)

The commands in the plan's draft were checked against this repo. Four of them would
have failed or done the wrong thing:

| Plan draft said | Actual | Source |
|---|---|---|
| `docker exec -i postgres-testnet psql ...` | No Postgres container exists. Postgres 18 is a **system** package on the VPS. Use `sudo -u postgres psql`. | `terraform/scripts/bootstrap.sh:63-81`, `vps-node-status.yml:35` |
| `CREATE DATABASE bps_testnet OWNER bps` | There is no `bps` role. The application role is **`dcc`** (`POSTGRES__USER`). | `bootstrap.sh:376`, `bootstrap.sh:305` |
| `BPS_STARTING_HEIGHT=0` in the env file | The compose file pins **`BPS_STARTING_HEIGHT: "1"`** under `environment:`, which overrides `env_file`. The BlockchainUpdates gRPC server **rejects 0** ("must be > 0"). Leave it at 1. | `compose/blockchain-postgres-sync.yml:20-24` |
| `select max(height) from blocks_raw` | No `blocks_raw` table. Blocks live in **`blocks_microblocks`**. | BPS migration `2022-04-27-111623_initial/up.sql:12` |

Also verified:

- **Container:** `blockchain-postgres-sync-testnet`, compose project
  `blockchain-postgres-sync-testnet`, file `/opt/dcc/compose/blockchain-postgres-sync.yml`
  (`compose/blockchain-postgres-sync.yml`).
- **Database name:** the BPS container reads it from `POSTGRES__DATABASE` in
  `/opt/dcc/secrets/blockchain-postgres-sync-testnet.env`. Terraform defaults it to **`bps_testnet`**
  (`terraform/main.tf:151`), and every workflow that queries it uses `bps_testnet`.
  Read it from the env file rather than assuming (step 1).
  - There is no `dcc_<network>` database (live databases 2026-10-18: `postgres`, `admin_testnet`,
    `bps_testnet`). The matcher uses no Postgres database, and `bootstrap.sh` now creates `bps_<network>`.
- **Schema:** the consumer **migrates on start**. `consumer` calls `db::run_pending_migrations` before it
  connects to the node or Redis (`apps/blockchain-postgres-sync/src/bin/consumer.rs`, `src/lib/db.rs`) and logs
  `schema migrations up to date` with the list it applied. The separate `./migration up` binary in the same
  image is only for manual maintenance (`./migration` lists/applies/reverts by hand). So after a drop there is
  no manual migration step: start BPS and read the log (step 5). The newest migration in the deployed image is
  the last one in `apps/blockchain-postgres-sync/migrations/` (2026-12-02: `2026-10-19-000005_txs_18_transfer_recipient`,
  or `2026-12-02-000001_service_role_grants` once ECO-2119 is deployed). It also re-grants the read-only
  `dcc_ro` and `dcc_pairs` roles on the fresh database.
- **Redis:** BPS publishes through `BPS_REDIS_URL` (envy prefix `BPS_`, so the variable is `BPS_REDIS_URL`, not
  `REDIS_URL`; `REDIS_URL` belongs to the scanner). It is rendered into
  `/opt/dcc/secrets/blockchain-postgres-sync-testnet.env` by `scripts/render-service-env.sh` (a required key).
  For every data-entry change BPS sets the key `topic://state/<address>/<key>`, publishes on the same channel and
  adds the key to the set `topic://state-index/<address>` (`src/lib/publisher.rs`); websocket-api reads that
  index. These keys describe the dead chain after a re-genesis and **must be flushed** (step 4).
- **Other readers of the same DB:** `data-service-testnet` (PG* vars from the same env
  file). Stop it first, or it will hold connections and serve errors mid-reset.
- **Health / progress signals:** `GET 127.0.0.1:9090/readiness` (DB pool) and
  `GET 127.0.0.1:9090/metrics` → `bps_last_synced_height`. The consumer also logs
  `Start fetching updates from height N` at start (`src/lib/consumer/mod.rs`).

## Preconditions

- [ ] The node on the VPS (`node-scala-testnet`) is on the **new** chain and advancing:
      `curl -s http://127.0.0.1:6869/blocks/height` returns a height that goes up.
      BPS streams from the node's BlockchainUpdates gRPC on `:6881`.
- [ ] You are on the VPS as `deploy` (sudo). Never print the env file. The commands below
      read only the non-secret `POSTGRES__DATABASE` / `POSTGRES__USER` keys.

## Full reset (after a re-genesis)

```bash
# on the VPS
# 1. Resolve names from the live env file (non-secret keys only)
DB=$(sudo grep '^POSTGRES__DATABASE=' /opt/dcc/secrets/blockchain-postgres-sync-testnet.env | cut -d= -f2-)
OWNER=$(sudo grep '^POSTGRES__USER=' /opt/dcc/secrets/blockchain-postgres-sync-testnet.env | cut -d= -f2-)
echo "DB=$DB OWNER=$OWNER"            # expect: DB=bps_testnet OWNER=dcc -- STOP if anything else
IMG=$(docker inspect -f '{{.Config.Image}}' blockchain-postgres-sync-testnet)
echo "BPS image: $IMG"

# 2. Stop the writer and the reader
docker stop blockchain-postgres-sync-testnet data-service-testnet

# 3. (optional) keep a dump of the old chain's index, for forensics
sudo install -d -o deploy -g deploy /opt/dcc/backup
sudo -u postgres pg_dump -Fc "$DB" > "/opt/dcc/backup/${DB}.$(date +%F).dump"

# 4. ⛔ Drop and recreate the database, then flush the old chain's Redis keys.
#    PG 18: WITH (FORCE) terminates leftover sessions. Roles survive DROP DATABASE; grants do not
#    (the first BPS start re-applies them through its migrations).
sudo -u postgres psql -v ON_ERROR_STOP=1 \
  -c "DROP DATABASE IF EXISTS \"$DB\" WITH (FORCE);" \
  -c "CREATE DATABASE \"$DB\" OWNER \"$OWNER\";"
#    Redis flush: only the BPS keys. NEVER FLUSHALL/FLUSHDB (the scanner faucet limiter lives in the same
#    Redis). The container has REDISCLI_AUTH set, so no password is typed or printed. --scan + UNLINK is
#    non-blocking; keys are passed NUL-separated because data-entry keys may contain spaces.
for PAT in 'topic://state/*' 'topic://state-index/*'; do
  docker exec redis-testnet sh -c \
    "redis-cli --scan --pattern '$PAT' | while IFS= read -r k; do printf '%s\\0' \"\$k\"; done | xargs -0 -r -n 500 redis-cli unlink" \
    | awk '{n+=$1} END {print "'"$PAT"': unlinked " n+0 " keys"}'
done
docker exec redis-testnet redis-cli --scan --pattern 'topic://state*' | head -3   # expect: no output

# 5. Start BPS. It applies the schema itself, then streams from BPS_STARTING_HEIGHT (stays 1, from the compose file).
docker start blockchain-postgres-sync-testnet
sleep 20
docker logs blockchain-postgres-sync-testnet 2>&1 | grep -E 'schema migrations up to date|Start fetching updates from height' | head
# expect: "schema migrations up to date" with applied = [... newest migration last]
#         "Start fetching updates from height 1"
```

If the log shows `InconsistentDataError`, BPS found a stored genesis or last block that does not match the node:
the database was not dropped, or the node is not on the new chain. Re-check step 4 and the preconditions.

### Verify caught up

```bash
# on the VPS
sudo -u postgres psql -d "$DB" -tAc "select max(height) from blocks_microblocks"
curl -s http://127.0.0.1:6869/blocks/height
curl -s http://127.0.0.1:9090/metrics | grep '^bps_last_synced_height'
```

Pass: all three numbers are within a few blocks of each other, and the first and third keep
rising between two samples taken a minute apart.

### Bring the reader back

```bash
docker start data-service-testnet
# or, to re-read its env file: cd /opt/dcc/compose && IMAGE_TAG=$(docker inspect -f '{{.Config.Image}}' data-service-testnet) NETWORK=testnet docker compose -p data-service-testnet -f data-service.yml up -d --force-recreate
curl -s -o /dev/null -w '%{http_code}\n' https://testnet-data-service.decentralchain.io/transactions/exchange?limit=1
# expect: 200
```

## Restart only (no re-genesis)

This is the procedure for an outage or a node restart on the **same** chain, such as the
2026-09-17 Linode outage. BPS keeps its height in Postgres and resumes from there. On start
it rolls back `BPS_START_ROLLBACK_DEPTH` (default 1) blocks.

```bash
# on the VPS, once node-scala-testnet is up and advancing
docker restart blockchain-postgres-sync-testnet
docker logs --since 5m blockchain-postgres-sync-testnet 2>&1 | grep -E "Start fetching updates from height|exceeds|error" | head
```

If BPS reports a start height above the node's current height, the node is not caught up
yet. This happens when BPS restarts while the node is still syncing. Wait until
`curl -s http://127.0.0.1:6869/blocks/height` is past the height BPS asked for, then
`docker restart blockchain-postgres-sync-testnet` once more. **Do not drop the database
to fix this.** Then run [Verify caught up](#verify-caught-up).

## Scratch-copy rehearsal

The workflow `.github/workflows/bps-reset-rehearsal.yml` runs the full reset on a GitHub runner, never on a
live host: scratch Postgres 18 and Redis, a non-mining testnet node that syncs from the public testnet node,
and the BPS image. Run it again after any change to the steps above:
`gh workflow run bps-reset-rehearsal.yml`.

It differs from the VPS procedure in five ways:

- The scratch database is filled by BPS itself before the reset, not restored from the R2 dump. Restoring
  that dump is therefore **not** covered.
- Postgres is a container, so `psql` and `pg_dump` run through `docker exec`, not `sudo -u postgres`.
- `data-service` is not run, so [Bring the reader back](#bring-the-reader-back) is not covered.
- The database and role names are fixed in the workflow; step 1 (reading them from the env file) is not run.
- BPS is started with `docker run` and a hand-written env file, not `compose/blockchain-postgres-sync.yml`, so
  the compose file's `BPS_STARTING_HEIGHT: "1"` pin is not exercised (the workflow sets 1 itself).

### Result, 2026-12-21 (run 50861685364, BPS `00d378e7`)

- Step 4: `topic://state/*: unlinked 117 keys`, `topic://state-index/*: unlinked 26 keys`; no state key left,
  the unrelated key kept.
- Step 5: `schema migrations up to date` (newest migration `20261202000001`), then
  `Start fetching updates from height 1`.
- Expect one stream restart right after every BPS start while the node is still syncing: the node closes the
  gRPC stream (`ERROR updates source stopped with error: StreamError("gRPC stream closed by server")`), BPS logs
  `WARN updates stream lost, resubscribing` (`retry_in` 1s) and logs `Start fetching updates from height N` again,
  from the height it had stored. It happened once after the first start and once after the reset, and the index
  carried on both times. The cause on the node side is not known; do not read it as a failure unless it repeats.
- Verify caught up: passed about 8 minutes after the restart, with the indexed height, the node and
  `bps_last_synced_height` all at 254201, and the indexed height and the metric rising between samples. The
  first rehearsal (run 48683517463, 2026-12-11) gave the same result at 223945.

## Not covered / open

- Database names agree: terraform passes `POSTGRES_DATABASE = bps_<network>` (`terraform/main.tf`)
  and `bootstrap.sh` creates that database and `admin_<network>`. Both are dumped daily to R2 by
  `scripts/pg-backup.sh` (DR.md); restoring from that dump is an alternative to the re-sync below
  when the chain itself is unchanged.
- websocket-api needs no restart: it re-reads Redis. If a client still sees an old value after BPS has caught
  up, restart `websocket-api-testnet` once.
