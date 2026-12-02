#!/usr/bin/env python3
"""
Alertmanager webhook → GitHub Issues.
Creates/closes GitHub issues when Prometheus alerts fire/resolve.
Runs as a lightweight HTTP server on localhost:9099.

Required env vars:
  GITHUB_TOKEN   — PAT with repo scope (write:issues)
  GITHUB_REPO    — owner/repo (e.g. Decentral-America/infra)
"""
import http.server, json, os, threading, time, urllib.request, urllib.error, logging

logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
log = logging.getLogger(__name__)

PORT       = int(os.getenv('ALERT_WEBHOOK_PORT', '9099'))
# GITHUB_TOKEN if set; otherwise the admin-dashboard's fine-grained PAT, which the shared secrets env file
# already provides and which can open issues on Decentral-America/infra. No GITHUB_TOKEN was ever
# provisioned, so the webhook dropped every alert ("GITHUB_TOKEN not set").
GITHUB_TOKEN = os.getenv('GITHUB_TOKEN') or os.getenv('ADMIN_DASHBOARD_GITHUB_PAT', '')
GITHUB_REPO  = os.getenv('GITHUB_REPO', 'Decentral-America/infra')
API_BASE     = f'https://api.github.com/repos/{GITHUB_REPO}'
AM_URL       = os.getenv('ALERTMANAGER_URL', 'http://127.0.0.1:9093')
RECONCILE_S  = int(os.getenv('ALERT_RECONCILE_SECONDS', '600'))
MARKER       = 'Auto-opened by Alertmanager'   # only issues carrying this body line are ever auto-closed

def gh(method: str, path: str, body: dict | None = None) -> dict:
    data = json.dumps(body).encode() if body else None
    req  = urllib.request.Request(
        f'{API_BASE}/{path}',
        data=data,
        method=method,
        headers={
            'Authorization': f'Bearer {GITHUB_TOKEN}',
            'Accept': 'application/vnd.github+json',
            'Content-Type': 'application/json',
            'X-GitHub-Api-Version': '2022-11-28',
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return json.loads(raw) if raw else {'status': r.status}  # 204 (e.g. workflow dispatch) has no body
    except urllib.error.HTTPError as e:
        log.error('GitHub API %s %s → %s %s', method, path, e.code, e.read()[:200])
        return {}

def open_issues() -> list:
    # Matched by title/body only. GitHub silently drops `labels` on issue creation when the token lacks push
    # access, so a label filter here missed the webhook's own issues and resolved alerts never closed
    # (test-fire #186, 2026-10-10). Pull requests also come back from /issues; skip them.
    found = []
    for page in (1, 2, 3):
        issues = gh('GET', f'issues?state=open&per_page=100&page={page}')
        if not isinstance(issues, list):
            break
        found += [i for i in issues if 'pull_request' not in i]
        if len(issues) < 100:
            break
    return found

def alert_issues(name: str) -> list:
    """Every open webhook-created issue of one alert name (there can be several: one per instance)."""
    return [i for i in open_issues()
            if i.get('title', '').startswith(f'[ALERT] {name}:') and MARKER in (i.get('body') or '')]

def find_open_issue(title_prefix: str) -> int | None:
    for issue in open_issues():
        if issue.get('title', '').startswith(title_prefix):
            return issue['number']
    return None

def active_alert_names() -> set | None:
    """Names Alertmanager currently holds, or None when that cannot be trusted (unreachable, or no
    Watchdog: then Prometheus is not delivering and "absent" does not mean "resolved")."""
    try:
        with urllib.request.urlopen(f'{AM_URL}/api/v2/alerts', timeout=10) as r:
            names = {a.get('labels', {}).get('alertname') for a in json.loads(r.read())}
    except (OSError, ValueError) as e:
        log.warning('Alertmanager query failed: %s', e)
        return None
    return names if 'Watchdog' in names else None

def request_close(num: int, name: str) -> None:
    # This token cannot comment on or close issues (403), but can dispatch workflows: the
    # alert-issues.yml workflow closes it with the workflow token.
    r = gh('POST', 'actions/workflows/alert-issues.yml/dispatches',
           {'ref': 'main', 'inputs': {'issue_number': str(num), 'alertname': name}})
    if r.get('status') == 204:
        log.info('Requested close of issue #%s: alert %s resolved', num, name)
    else:
        log.warning('Close request for issue #%s failed', num)

def resolve(name: str) -> None:
    active = active_alert_names()
    if active is None:
        log.warning('Resolved alert %s: Alertmanager state unknown, leaving it to the reconciler', name)
        return
    if name in active:
        log.info('Resolved alert %s: another instance is still active, keeping the issue open', name)
        return
    issues = alert_issues(name)
    if not issues:
        log.warning('Resolved alert %s has no open issue to close', name)
    for issue in issues:
        request_close(issue['number'], name)

def reconcile(previous: set) -> set:
    """Close issues whose alert is gone but whose `resolved` notification never arrived (Alertmanager or
    webhook restart, GitHub error). An issue must be stale on two consecutive passes. Returns the
    issue numbers that were stale in this pass."""
    active = active_alert_names()
    if active is None:
        return set()
    stale = set()
    for issue in open_issues():
        title = issue.get('title', '')
        if not title.startswith('[ALERT] ') or MARKER not in (issue.get('body') or ''):
            continue
        name = title[len('[ALERT] '):].split(':', 1)[0]
        if name in active:
            continue
        stale.add(issue['number'])
        if issue['number'] in previous:
            request_close(issue['number'], name)
    return stale

def reconcile_forever() -> None:
    stale: set = set()
    while True:
        time.sleep(RECONCILE_S)
        try:
            stale = reconcile(stale)
        except Exception as e:
            log.error('Reconcile failed: %s', e)

def handle_alert(alert: dict) -> None:
    name    = alert.get('labels', {}).get('alertname', 'Unknown')
    status  = alert.get('status', 'firing')
    sev     = alert.get('labels', {}).get('severity', 'unknown')
    summary = alert.get('annotations', {}).get('summary', name)
    desc    = alert.get('annotations', {}).get('description', '')
    prefix  = f'[ALERT] {name}'

    if status == 'firing':
        existing = find_open_issue(prefix)
        if existing:
            log.info('Alert %s already open as issue #%s', name, existing)
            return
        body = (
            f'## {sev.upper()} — {summary}\n\n'
            f'{desc}\n\n'
            f'**Network:** testnet  \n'
            f'**Alert:** `{name}`  \n'
            f'**Severity:** {sev}  \n\n'
            f'> Auto-opened by Alertmanager. Close when resolved.\n'
        )
        result = gh('POST', 'issues', {
            'title': f'{prefix}: {summary}',
            'body': body,
            'labels': ['alert', f'severity:{sev}'],
        })
        if result.get('number'):
            log.info('Created issue #%s for alert %s', result['number'], name)
            # Labels are added by .github/workflows/alert-issues.yml (issues: opened): this token cannot label.
        else:
            log.warning('Failed to create issue for alert %s', name)

    elif status == 'resolved':
        resolve(name)

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        # Healthcheck target (compose/prometheus.yml). 503 without GITHUB_TOKEN:
        # in that state no alert can open a GitHub issue (gh() gets 401), so the
        # container must not report healthy.
        if self.path != '/healthz':
            self.send_response(404); self.end_headers(); return
        ok = bool(GITHUB_TOKEN)
        self.send_response(200 if ok else 503); self.end_headers()
        self.wfile.write(b'ok' if ok else b'GITHUB_TOKEN not set')

    def do_POST(self):
        if self.path != '/alert':
            self.send_response(404); self.end_headers(); return
        length = int(self.headers.get('Content-Length', 0))
        payload = json.loads(self.rfile.read(length) or b'{}')
        for alert in payload.get('alerts', []):
            try:
                handle_alert(alert)
            except Exception as e:
                log.error('Error handling alert: %s', e)
        self.send_response(200); self.end_headers()
        self.wfile.write(b'OK')

    def log_message(self, *_): pass

if __name__ == '__main__':
    if not GITHUB_TOKEN:
        log.warning('GITHUB_TOKEN not set — alerts will not create issues')
    threading.Thread(target=reconcile_forever, daemon=True).start()
    log.info('Alert webhook listening on :%d → %s', PORT, GITHUB_REPO)
    http.server.HTTPServer(('127.0.0.1', PORT), Handler).serve_forever()
