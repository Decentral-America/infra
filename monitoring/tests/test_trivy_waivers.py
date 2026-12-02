"""Tests for scripts/check-trivy-waivers.py (ECO-2103) plus the real ledgers."""
import datetime
import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ctw", ROOT / "scripts" / "check-trivy-waivers.py")
ctw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ctw)
D = datetime.date(2026, 12, 2)


class Waivers(unittest.TestCase):
    def test_ok_and_comments(self):
        self.assertEqual(ctw.check("# c\n\nCVE-2026-1234 exp:2027-01-31\nGHSA-2r2c-cx56-8933 exp:2027-01-31\n", "f", D), [])

    def test_missing_date_fails(self):
        self.assertEqual(len(ctw.check("CVE-2026-1234\n", "f", D)), 1)

    def test_expired_fails(self):
        e = ctw.check("CVE-2026-1234 exp:2026-12-01\n", "f", D)
        self.assertEqual(len(e), 1)
        self.assertIn("EXPIRED", e[0])

    def test_too_far_out_fails(self):
        self.assertEqual(len(ctw.check("CVE-2026-1234 exp:2028-01-01\n", "f", D)), 1)

    def test_repo_ledgers_have_dates(self):
        for f in (".trivyignore", ".trivyignore.thirdparty"):
            text = (ROOT / f).read_text()
            errs = [e for e in ctw.check(text, f, D)]
            self.assertEqual(errs, [], f)


if __name__ == "__main__":
    unittest.main()
