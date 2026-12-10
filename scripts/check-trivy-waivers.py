#!/usr/bin/env python3
"""ECO-2103: every Trivy waiver needs an expiry date, and the check fails once it has passed.

Format (Trivy-native, so the scanner itself also stops honouring the entry after the date):
    CVE-2026-12345 exp:2027-01-31
Usage: check-trivy-waivers.py [--today YYYY-MM-DD] [FILE...]   (default: .trivyignore .trivyignore.thirdparty)
An expired waiver is not deleted automatically: re-review it, then either remove it (fixed image) or
extend `exp:` with a justification in the comment above it. Dates more than 180 days out are rejected.
"""
import datetime
import pathlib
import re
import sys

MAX_DAYS = 180
LINE = re.compile(r"^(CVE-\d{4}-\d{4,}|GHSA-[0-9a-z]{4}-[0-9a-z]{4}-[0-9a-z]{4})\s+exp:(\d{4}-\d{2}-\d{2})$")


def check(text, name, today):
    errors = []
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = LINE.match(line)
        if not m:
            errors.append(f"{name}:{n}: waiver without a valid `exp:YYYY-MM-DD` date: {line!r}")
            continue
        try:
            exp = datetime.date.fromisoformat(m.group(2))
        except ValueError:
            errors.append(f"{name}:{n}: invalid date {m.group(2)}")
            continue
        if exp < today:
            errors.append(f"{name}:{n}: waiver {m.group(1)} EXPIRED on {exp}: re-review, then remove or extend")
        elif (exp - today).days > MAX_DAYS:
            errors.append(f"{name}:{n}: {m.group(1)} expires {exp}, more than {MAX_DAYS} days out")
    return errors


def main(argv):
    today = datetime.date.today()
    if argv[:1] == ["--today"]:
        today, argv = datetime.date.fromisoformat(argv[1]), argv[2:]
    files = argv or [".trivyignore", ".trivyignore.thirdparty"]
    errors = []
    for f in files:
        errors += check(pathlib.Path(f).read_text(), f, today)
    for e in errors:
        print("ERROR", e)
    print(f"checked {len(files)} file(s): {'FAILED' if errors else 'ok'}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
