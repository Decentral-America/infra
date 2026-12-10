# Monitoring blind spots (ECO-2103)

Alerts live in `monitoring/alerts.yml` group `dcc-testnet-blindspots`; every rule has a promtool fixture in
`monitoring/tests/alerts_test.yml` (`promtool test rules`, run in CI).

| Blind spot | Alert / check | Source |
|---|---|---|
| Redis fills up, SET fails silently | `RedisMemoryNearMax` (>80% for 10 min), `RedisWritesRejectedOrEvicting` | redis_exporter (`job=redis`) |
| BPS swallows Redis SET/PUBLISH errors | `BpsRedisPublishErrors` | needs BPS counter `bps_redis_publish_errors_total` (see Follow-ups) |
| websocket path has no end-to-end check | `WebsocketUpdateCanaryFailing` | `scripts/ws-update-canary.py` + `monitoring/systemd/dcc-ws-canary.*` |
| VPS swap 100% used | `HostSwapExhausted` (<10% free for 30 min) | node_exporter |
| Flux controllers restart (16/19 in 47 days) | `[ALERT] InfraLiveness` when a flux-system pod terminated in the last 6 h | `clusters/testnet/apps/monitors/scripts/infra-liveness.py` (in cluster; no kube-state-metrics reaches the VPS Prometheus) |
| Trivy waivers never expire | `exp:YYYY-MM-DD` on every ID; CI step "Trivy waiver expiry" (`scripts/check-trivy-waivers.py`) fails after it, and Trivy itself stops ignoring the ID | `.trivyignore`, `.trivyignore.thirdparty` |

## Decision 1: Redis state keys, TTL or noeviction

Options: (a) TTL on state keys; (b) keep no TTL and `noeviction`; (c) keep `volatile-lru`.
Choice: (b). BPS writes the current value of each data-entry key as the snapshot new subscribers receive
(`publisher.rs`: "no TTL: blockchain state is permanent"), so a TTL would silently drop real state, and
`volatile-lru` only evicts keys that have a TTL, so with none it behaves like `noeviction` but hides that.
`compose/redis.yml` now says `noeviction` explicitly; keys with a TTL (faucet limiter) still expire normally.
Consequence: at maxmemory (256 MB) SET fails with OOM while PUBLISH keeps working; the two Redis alerts fire
before and at that point. Fix then is a higher `--maxmemory` (container limit 320m must grow with it) or pruning.
Applies on the next Redis redeploy (a restart of the Redis container).

## Decision 2: LKE capacity (one node, memory requests 68%)

Options: add a second node; shrink requests; leave as is.
Choice: leave as is for testnet (no new spend, 68% leaves headroom for one extra pod), re-decide when requests
pass 80% or before mainnet, which needs at least two nodes. Consequence: a node recycle still takes the whole
testnet LKE side down (Scenario A in `clusters/testnet/RUNBOOK.md`). Owner can override; the change is
`terraform/lke.tf` node count (not done here: needs a plan/apply).

## Live steps (not done in this change)

1. Deploy: `deploy-monitoring-stack.yml` ships `alerts.yml`; reload Prometheus. Redeploy Redis for `noeviction`.
2. Install the canary on the VPS: copy `scripts/ws-update-canary.py` to `/opt/dcc/scripts/`, the two systemd
   units to `/etc/systemd/system/`, create `/etc/dcc/ws-canary.env` with
   `WS_CANARY_TOPIC=topic://state/<address>/<key>` (a key that changes at least every few minutes),
   `systemctl enable --now dcc-ws-canary.timer`.
3. Test-fire each alert once (acceptance): post a synthetic alert to Alertmanager on the VPS, for example
   `curl -XPOST 127.0.0.1:9093/api/v2/alerts -H 'Content-Type: application/json' -d '[{"labels":{"alertname":"HostSwapExhausted","severity":"warning","network":"testnet"}}]'`,
   confirm the `[ALERT]` GitHub issue opens, then let it resolve and confirm it auto-closes. For the canary,
   also stop `dcc-ws-canary.timer` for 20 min. Record the issue and run links in the ticket.

## Follow-ups

- BPS must export `bps_redis_publish_errors_total` (increment where `publisher.rs` logs "Redis SET/PUBLISH
  failed"); until then `BpsRedisPublishErrors` has no series and cannot fire.
- Merge note: ECO-2104 deletes waivers from `.trivyignore.thirdparty`, which this change dates; keep the `exp:` suffix.
