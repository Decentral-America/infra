# DCC Mainnet-Launch Runbook (ordered execution)

> The sequenced execution plan for the remaining mainnet-readiness items, in **optimal order**
> (risk-ascending, dependency-aware). Companion to `MAINNET-READINESS.md` (the *what/why* + status)
> and `LEASING-CUSTODY-DESIGN.md` / `clusters/testnet/RUNBOOK.md` (the *how* for individual pieces).
> This doc is the *order of operations* for a real mainnet bring-up.
>
> **Why these aren't executed on the live testnet now:** a leasing migration is pointless without a
> **cold** treasury seed held off the node (a node-wallet treasury gives no blast-radius benefit);
> re-enabling P2P blacklisting risks re-triggering the RC#2 peer loop and must follow a root-cause fix;
> sentry topology + governance activation are genesis-time by nature. All are gated on cold keys,
> a careful test window, or the genesis itself — so they belong to the launch sequence below.

## Optimal order (and the rationale)
1. **Design & prerequisites** (zero risk) — finalize params, genesis, cold-key custody. Do first; nothing downstream is safe without it.
2. **Genesis + chain params + governance activation config** — the chain can't exist before this; everything else runs *on* it.
3. **Validator onboarding + cold-treasury leasing** — needs a live chain + finality healthy; must precede exposing the network widely.
4. **Sentry topology** — wrap the (now-funded) generators before the network is public-facing.
5. **P2P hardening (blacklisting + known-peers)** — last of the network changes; riskiest live-behavior change, and only safe once RC#2 is resolved and a curated peer set exists.
6. **Monitoring / IR / soak carry-over** — validate the whole thing end-to-end before opening it up.

> Rationale: put the **irreversible/foundational** work first (genesis), the **finality-dependent** work while finality is healthy (leasing), and the **live-peering-risk** work last (blacklisting) so a peering hiccup can't jeopardize the migration or genesis.

---

## Phase 1 — Genesis, chain params, governance activation
- **Genesis block:** define timestamp, initial base-target, block-delay, and the **initial token distribution** (treasury/foundation/validators/community) — publish it. Genesis addresses use the mainnet address-scheme byte (`?` per node-scala `BlockchainSettings`), distinct from testnet `!`.
- **Chain params:** decide + document `min-block-time`, `generation-period-length`, and the activation cadence (`feature-check-blocks-period` / `blocks-for-feature-activation`). Testnet uses `3000 / 2700` (90%); Waves mainnet default is `10000 / 9000` (80%) with a further +10k-block activation delay. **Pick deliberately** — longer periods give a small validator set more time to upgrade.
- **Governance activation (CFG-1):** pre-activate only a **small stable core** at genesis; gate all post-launch protocol changes — **including the BLS finality feature #25** — through on-chain **height/voting** activation. This is the biggest divergence from today's testnet (which pre-activates `{1–25,28}` from height 0) and is what makes governance real. `auto-shutdown-on-unsupported-feature` should stay on.
- **Committed-generators-hash enforcement (E1):** set `dcc.blockchain.custom.functionality.enforce-committed-generators-hash-from-height` to the **first generation-period boundary at/after feature #25 activates** (on a fresh mainnet with no legacy pre-hash blocks, this can be the first boundary). This makes the per-block `committedGeneratorsHash` — the compensating control for the state-hash committee exclusion — **mandatory** rather than optional. It is a height-gate: it is off by default (`2147483647`), and `0` means enforced from genesis, so only ever set it to a height where every producer already emits the hash. It needs a node release with ECO-2461. The mainnet node config sets the mainnet height; testnet and stagenet are pinned off in node-scala (`KnownChainParameters`), and a config that sets another value there stops the node at startup. Mechanism: node-scala `docs/decision-committed-generators-hash.md`. `maxCommittedGenerators` is already on by default (cap 1000) — no action needed.
- **Rehearse on a fresh testnet/localnet** before the real genesis: bring up with only the core pre-activated, then vote #25 in at a height, confirm the activation delay + upgrade window behave.

## Phase 2 — Validator onboarding + cold-treasury leasing
- **Per generator:** generate a **cold/offline treasury seed** (never loaded on a node; custody in KeePassium / air-gapped), fund it from the genesis distribution, then **lease** the stake to the generator's hot account, keeping ~5,000 DCC hot. Full mechanics + the depth ordering hazard are in `LEASING-CUSTODY-DESIGN.md` (rehearsal ✅ validated on testnet 2026-07-16).
- **Sequence:** one generator at a time; wait `generatingBalanceDepth` before the next so ≥2/3 committed stake (finality) holds throughout. Sign treasury txs **offline**; broadcast the signed tx from any node.
- **Onboarding:** each generator broadcasts `CommitToGeneration` (tx 19, 100-DCC deposit) per generation period; rely on in-process `self-commit-to-generation` (node-scala PR #60) as on testnet + finality-headroom monitoring.
- **Decentralization:** onboard independent validators (not all operator-run) before/at launch so no single party holds >1/3 (finality-halt) or >1/2 (liveness) of generating stake.

## Generation commitment (required before the feature 25 vote)

Once feature 25 is active, each block producer must be committed to every generation period. Every miner config sets `self-commit-to-generation = yes` (checked by `scripts/tests/render-networks.test.sh`); it does nothing before activation.

**Producer balance.** Feature 1 is not active on mainnet, so the generating minimum is 10,000 DCC. Each commitment holds a 100 DCC deposit until its period ends, and the current and next period overlap, so a producer needs at least **10,200 DCC** generating balance plus the commitment fee. Recorded 2026-12-23 at height 2,629,963: producer `3DhKtKgynxyh9K2YrEMLgLBM8AMuLkKdkRn` (all of the last 100 blocks) had a generating balance of about 5,052,158 DCC.

**Watching it.** The exporter reports `dcc_producer_committed_next_period` for the addresses in `PRODUCER_ADDRESSES`; `ProducerNotCommitted` fires when one is missing with the period more than 60% elapsed. `monitoring/` is testnet-only today: mainnet needs a monitoring plane with this variable set.

**If the alert fires** (act before the period ends):

1. `GET /generators/at/<next period start>` to confirm the producer is missing.
2. Check the producer's log for `Self-commit` lines (rejected, re-broadcast, failed) and check its balance and peers.
3. If it has not landed, submit a `CommitToGeneration` transaction (type 19) for the next period from the producer's own node, and confirm it appears in `/generators/at/<next period start>`.
4. Do not let the period end without the producer committed.

**Gate.** Do not start the feature 25 vote until: the rendered configs above are deployed, the node image in `node-config/mainnet/vps-image.env` includes in-process self-commit, the producer balance is re-checked, and the alert is live on mainnet.

---

## Phase 3 — Sentry-node topology
- Run each **generator with no public IP** (or a non-gossiped `declared-address`), reachable only by a small fleet of public **sentry/relay** nodes that mark the generator as a **private peer** (don't gossip its address). Primary purpose: DDoS/eclipse protection for the block producers.
- Maps onto node-scala's `known-peers` / `declared-address` settings: sentries list each other + public seeds; generators list only their sentries; sentries list generators as private.
- Add sentry uptime to the `dcc_service_up` monitoring set.

## Phase 4 — P2P hardening (blacklisting + known-peers)

### RC#2 root cause — VERIFIED in current node-scala (2026-07-16)
`enable-blacklisting=no` + `known-peers=[]` today weaken eclipse resistance; they were set to stop the RC#2 gen-0/gen-1 ~60s suspension loop (`[[project_dcc_rc2_fix]]`). Confirmed against code:
- `PeerDatabaseImpl.blacklist()` bans an IP for `black-list-residence-time` (now **15m**, was 1h) whenever `enable-blacklisting` — and **has no exemption for known/trusted peers**. `nextConnectionCandidate` rejects any blacklisted address for the full window.
- `blacklistAndClose` fires on **transient/honest** conditions, not just malice: `RxExtensionLoader` ("did not return signatures / likely on a fork", "invalid block(s) in signatures"), and `ExtensionAppender`/`BlockAppender`/`MicroblockAppender` append-validation failures — i.e. a normal reorg or a peer briefly on a different tip.
- So an honest generator that trips a transient validation failure is IP-banned 15m with no exemption. In a **small validator set** that can knock a generator out of the finality committee → drop committed stake < 2/3 → finality stall. The gen-nodes-on-a-fork case just made it a *sustained* loop.

**Conclusion:** the problem isn't blacklisting per se — it's blacklisting **without a trusted-peer exemption**, which is unsafe for a small committee. Blacklisting is still wanted for eclipse resistance against *untrusted* peers.

### The fix (three complementary layers)
1. **Sentry topology (Phase 3) is the structural fix** — with sentries, generators peer **only** with their own trusted sentries, so generators can never blacklist each other; blacklisting runs at the public sentries against untrusted peers, where it belongs. This is why Phase 3 precedes Phase 4.
2. **Known-peers blacklist exemption — ✅ DONE in node-scala** (`feat/endorsement-rebroadcast`, PR #21). `PeerDatabaseImpl.blacklistOrSuspend` (the automatic protocol-trigger path used by `blacklistAndClose`) now **suspends a configured known-peer briefly instead of applying the 15m ban** — untrusted peers still get the full blacklist. The low-level `blacklist()` and the operator `/debug/blacklist` stay unconditional (deliberate admin action). Unit-tested + `BlacklistTestSuite` green. This is the targeted root-cause fix; the sentry topology (1) is still the structural defense-in-depth.
3. **Config:** re-enable `enable-blacklisting=yes`, populate a **curated `known-peers`** across regions/ASNs (seeds + sentries), keep `black-list-residence-time` short (≤15m), keep defaults (`max-single-host-connections=3`, in/out caps 100), keep `suspension-residence-time` + `invalid-blocks-storage.timeout` short so any transient ban self-heals. Optional: set `dcc.network.min-supported-app-version` to a **conservative** major (below the version deployed everywhere) to refuse downgraded peers — leave `0` unless you have a reason, since a too-high floor can partition a rolling upgrade.

### Rollout
Implement (2) + populate known-peers, then **validate on testnet** in a watched window: flip `enable-blacklisting=yes`, monitor `dcc_peers_connected` + finality lag; the exemption should mean the generators/sentries are never banned. Keep the config revert ready. Do **not** re-enable blacklisting without either the sentry topology (1) or the exemption (2) in place.

## Phase 5 — End-to-end validation before opening up
- Run the fault **soak** (RUNBOOK Scenario E) on the mainnet-config chain: generator down / partition / restore, confirming finality degrades gracefully and recovers.
- Confirm all `ServiceDown` / finality / block-production alerts fire correctly; dashboards populated.
- Walk the **incident-response runbooks** (RUNBOOK §Incident Response) as tabletop: chain halt, finality stall, key compromise, fork.
- External consensus/security audit sign-off (esp. for HotStuff — `dcc.hotstuff.authoritative = true` is now live on **testnet only** since 2026-08-03, by explicit human decision ahead of this audit; mainnet stays observational until it closes — see `node-scala/docs/hotstuff-audit-readiness.md` §8).

## Launch gate checklist
- [ ] Genesis + distribution published; mainnet chain-id (`?`) + params locked.
- [ ] Only a stable core pre-activated; #25 + others gated through governance voting.
- [ ] `enforce-committed-generators-hash-from-height` set to the first period boundary ≥ #25 activation (E1).
- [ ] Cold treasuries funded; stake **leased** to generators; ~5k DCC hot each; finality healthy.
- [ ] ≥ enough independent validators that no party holds >1/3 generating stake.
- [ ] Sentry topology live; generators not publicly reachable.
- [ ] RC#2 resolved; blacklisting on; curated known-peers.
- [ ] Soak passed on mainnet config; alerts + dashboards + IR runbooks validated.
- [ ] Secrets: all cold/hot keys in KeePassium + SOPS as appropriate; age keys for all networks custodied.
  Testnet API-key rotation status/procedure lives in `SECURITY.md` §"Known Issues" — same discipline
  (never let a real key transit an unencrypted diff) applies to mainnet key generation from day one.
- [ ] External audit sign-off.
- [ ] **Mainnet LKE: `lke_ha = true` + dedicated CPU nodes + ≥2 node pool size.** Currently
  `lke_ha=false`, shared CPU, single node (`terraform/lke.tf:11-12`) — acceptable for testnet only.
  Pod anti-affinity (`preferredDuringSchedulingIgnoredDuringExecution`) is already present in
  `clusters/testnet/apps/nodes.yaml` but only takes effect with ≥2 nodes.
- [ ] **T0 DeterministicFinality 60-day mainnet-config stabilization soak** — not yet started; clock
  starts once a mainnet-config soak run begins (see Phase 5).
- [ ] **Mainnet operator notice** — 8 weeks' advance notice to node operators before activating feature
  #25, once T0 soak clock has run.
- [ ] **Stagenet validation run** — legacy → modern node handoff at 10k blocks, verify no chain splits.
  Not yet run.

---
_Status of the pieces (2026-08-13, supersedes the 2026-07-16 note below): security/monitoring hardening
+ IR runbooks + leasing design & rehearsal remain DONE on testnet. T2 HotStuff's shell rework (the
`view=block-height`-on-an-NG-chain fix `docs/hotstuff-step5-findings-and-rework.md` called for) is now
also DONE and live authoritative on **testnet only** since 2026-08-03 — narrowed but not fully closed
(no live multi-node evidence of an actual committee-epoch transition yet, unit/DST-simulation only). The
items above remain the launch-time execution, gated on cold keys, the RC#2 fix, and the mainnet genesis._

_Status of the pieces (2026-07-16, kept for history): security/monitoring hardening + IR runbooks +
leasing design & rehearsal are DONE on testnet. The items above are the launch-time execution, gated on
cold keys, the RC#2 fix, and the mainnet genesis. See `MAINNET-READINESS.md` for the full findings +
citations._
