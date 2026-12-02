#!/usr/bin/env bash
# ECO-2119: the data-service Postgres roles must be created from code, not by hand.
# Run: bash scripts/tests/pg-roles.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
B="${ROOT}/terraform/scripts/bootstrap.sh"

for r in dcc_ro dcc_pairs; do
  grep -q "for ROLE in dcc_ro dcc_pairs" "${B}" || fail "bootstrap does not create ${r}"
  grep -q "ALTER ROLE ${r} WITH PASSWORD" "${ROOT}/scripts/push-secrets-local.sh" || fail "push-secrets-local.sh does not set the ${r} password"
  grep -q "ALTER ROLE ${r} WITH PASSWORD" "${ROOT}/.github/workflows/push-secrets.yml" || fail "push-secrets.yml does not set the ${r} password"
done
grep -q "GRANT SELECT ON ALL TABLES IN SCHEMA public TO dcc_ro, dcc_pairs" "${B}" || fail "bootstrap: missing SELECT grant"
grep -q "ALTER DEFAULT PRIVILEGES FOR ROLE dcc IN SCHEMA public GRANT SELECT ON TABLES TO dcc_ro, dcc_pairs" "${B}" || fail "bootstrap: missing default privileges"
grep -q "GRANT INSERT, UPDATE, DELETE, TRUNCATE ON public.pairs TO dcc_pairs" "${B}" || fail "bootstrap: dcc_pairs write grant on pairs missing"
# The role passwords must never be a literal in the script.
grep -nE "PASSWORD '[^$']" "${B}" | grep -v "format(" && fail "bootstrap has a literal role password" || true
bash -n "${B}" || fail "bootstrap.sh syntax"
echo "pg-roles.test.sh: OK"
