# Alert issues: how they close, and the 2026-11 backlog (ECO-2102)

## Why they did not close

| Issues | Opened by | Cause |
|---|---|---|
| #313-#316 (`ServiceDown` x4), #320/#321 (`EndpointProbeFailed` x2) | `alert-webhook` | The resolve path looked up only the FIRST open issue titled `[ALERT] <name>`, so with several issues per alert name the others were never closed (inferred from the code; four same-name issues were created within 5 s on 2026-11-01). A `resolved` notification lost to an Alertmanager or webhook restart was never retried (inferred; VPS logs not read). |
| #244 `InfraLiveness`, #286 `CanaryTransactionFailed`, #289 `MatcherSettlementCanaryFailed` | in-cluster monitors | By design: monitors only create issues, resolution is manual (`runbooks/in-cluster-monitors.md`). |
| #327 admin e2e | `admin-e2e.yml` | The job files/comments on failure and had no step that closes on success. |

Fixed: `monitoring/alert-webhook.py` closes every issue of a resolved alert name once Alertmanager holds no
instance of it, and reconciles every 10 min (two consecutive passes, only while `Watchdog` is present, only
issues it opened). `admin-e2e.yml` closes its issue after a green full run on main.

## #327: regression of ECO-97?

ECO-97 made failures file an issue, which is what happened (full run 41339728527, failed 2026-11-01 19:03Z).
The next full run on main passed: <https://github.com/Decentral-America/infra/actions/runs/41344083458>
(2026-11-01 19:54Z); later runs listed that day are green too (latest 41359744223, a smoke run, 22:58Z). Stale,
not a regression on that evidence. No run exists since, so dispatch a fresh full run before closing.

## Closing the backlog (live, not done by this change)

```bash
R=Decentral-America/infra
gh issue list -R $R --state open
gh workflow run admin-e2e.yml -R $R -f suite=full      # green run closes #327 itself once this is on main
```

Close each other issue only after its condition is confirmed, with the evidence link:
- #313-#316, #320, #321: after deploying the new webhook (`deploy-monitoring-stack.yml`), confirm the alert is
  absent (`curl -s 127.0.0.1:9093/api/v2/alerts` on the VPS); the reconciler then closes them within 20 min.
- #286: a green `canary-transaction` Job; #289: a green `matcher-canary` Job; #244: green `infra-liveness`
  (needs ECO-2101 first).
- Newer ones seen on 2026-12-02 (#408, #409 `LkeLogPollStale`, #411 `alert-webhook` memory 85%, #412
  `AlertmanagerNotificationsFailing`) are current conditions to fix, not stale; check #411/#412 right after the
  webhook deploy. Done when only the Dependency Dashboard (#3) is open.
