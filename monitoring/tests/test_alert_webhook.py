"""Unit tests for monitoring/alert-webhook.py resolve and reconcile paths (ECO-2102). No network."""
import importlib.util
import pathlib
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("alert_webhook", ROOT / "monitoring" / "alert-webhook.py")
wh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wh)


def issue(n, title, body="> Auto-opened by Alertmanager. Close when resolved."):
    return {"number": n, "title": title, "body": body}


ISSUES = [issue(313, "[ALERT] ServiceDown: admin"), issue(314, "[ALERT] ServiceDown: data-service"),
          issue(244, "[ALERT] InfraLiveness: x", "monitor job body"), issue(321, "[ALERT] EndpointProbeFailed: m")]


class Resolve(unittest.TestCase):
    def run_resolve(self, active):
        closed = []
        with mock.patch.object(wh, "active_alert_names", return_value=active), \
             mock.patch.object(wh, "open_issues", return_value=ISSUES), \
             mock.patch.object(wh, "request_close", lambda n, a: closed.append(n)):
            wh.handle_alert({"status": "resolved", "labels": {"alertname": "ServiceDown"}})
        return closed

    def test_closes_every_duplicate_issue(self):
        self.assertEqual(self.run_resolve({"Watchdog"}), [313, 314])

    def test_keeps_issue_while_another_instance_fires(self):
        self.assertEqual(self.run_resolve({"Watchdog", "ServiceDown"}), [])

    def test_unknown_state_closes_nothing(self):
        self.assertEqual(self.run_resolve(None), [])


class Reconcile(unittest.TestCase):
    def test_needs_two_passes_and_skips_monitor_issues(self):
        closed = []
        with mock.patch.object(wh, "active_alert_names", return_value={"Watchdog", "EndpointProbeFailed"}), \
             mock.patch.object(wh, "open_issues", return_value=ISSUES), \
             mock.patch.object(wh, "request_close", lambda n, a: closed.append(n)):
            first = wh.reconcile(set())
            self.assertEqual((first, closed), ({313, 314}, []))
            wh.reconcile(first)
        self.assertEqual(closed, [313, 314])

    def test_no_watchdog_means_unknown(self):
        with mock.patch.object(wh, "active_alert_names", return_value=None):
            self.assertEqual(wh.reconcile({313}), set())


if __name__ == "__main__":
    unittest.main()
