#!/usr/bin/env bash
# Tests for scripts/render-caddyfile.sh. Run: bash scripts/tests/render-caddyfile.test.sh
# `caddy validate` of the same output runs as a separate CI step (needs docker).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUT="${ROOT}/scripts/render-caddyfile.sh"
TFVARS="${ROOT}/terraform/testnet.tfvars"
fail() { echo "FAIL: $*" >&2; exit 1; }

out="$(NODE_API_KEY=k-node E2E_BYPASS_KEY=k-bypass SELF_IP=192.0.2.10 bash "${SUT}" "${TFVARS}")"

# Every local upstream overwrites X-Real-IP with the TCP peer (data-service trusts that header).
n_local=$(grep -cE '^\s*reverse_proxy 127\.0\.0\.1:[0-9]+ \{$' <<<"${out}")
n_xrip=$(grep -cE '^\s*header_up X-Real-IP \{remote_host\}$' <<<"${out}")
[[ "${n_local}" -ge 8 ]] || fail "expected >= 8 local reverse_proxy blocks, got ${n_local}"
[[ "${n_local}" == "${n_xrip}" ]] || fail "${n_local} local upstreams but ${n_xrip} X-Real-IP overrides"
# No upstream through "localhost" (may resolve to ::1 once services bind 127.0.0.1 only).
if grep -qE 'reverse_proxy localhost' <<<"${out}"; then fail "localhost upstream present"; fi
# Edge rate limits on data-service and websocket hosts.
grep -q 'zone ds_per_ip' <<<"${out}" || fail "no ds_per_ip zone"
grep -q 'zone ws_per_ip' <<<"${out}" || fail "no ws_per_ip zone"
grep -q 'not remote_ip 192.0.2.10 127.0.0.1 ::1' <<<"${out}" || fail "self IP not exempt"
# Secrets appear only where intended.
[[ "$(grep -c 'k-node' <<<"${out}")" == "1" ]] || fail "node key must appear exactly once"
# Every site block logs through the redacted snippet (no raw access log leaking keys/query strings).
# The loopback metrics site (127.0.0.1:2020) is the one site without an access log; it is not public.
n_sites=$(grep -E '^[^[:space:]#(}][^{]*\{$' <<<"${out}" | grep -cv '^http://127\.0\.0\.1:2020 {$')
n_redacted=$(grep -cE '^\s*import redacted_log$' <<<"${out}")
[[ "${n_sites}" -ge 6 ]] || fail "expected >= 6 site blocks, got ${n_sites}"
[[ "${n_sites}" == "${n_redacted}" ]] || fail "${n_sites} site blocks but ${n_redacted} 'import redacted_log'"
# The matcher answers its own CORS headers; Caddy must strip them (else browsers see two values).
matcher_block=$(awk '/^[^[:space:]#(}][^{]*\{$/ {if (blk ~ /127\.0\.0\.1:6886/) {print blk}; blk=""} {blk = blk $0 "\n"} END {if (blk ~ /127\.0\.0\.1:6886/) print blk}' <<<"${out}")
[[ -n "${matcher_block}" ]] || fail "matcher site block (127.0.0.1:6886) not found"
grep -qE '^\s*header_down -Access-Control-Allow-Origin$' <<<"${matcher_block}" || fail "matcher does not strip Access-Control-Allow-Origin"
grep -qE '^\s*header_down -Access-Control-Allow-Credentials$' <<<"${matcher_block}" || fail "matcher does not strip Access-Control-Allow-Credentials"
# Node API denylist matchers must all exist.
for m in @admin_paths @admin_sign @admin_peers_write @wallet_write; do
  grep -qE "^\s*${m}( |\$)" <<<"${out}" || fail "node denylist matcher ${m} missing"
done
# Fail closed without SELF_IP.
if NODE_API_KEY=a E2E_BYPASS_KEY=b bash "${SUT}" "${TFVARS}" >/dev/null 2>&1; then fail "missing SELF_IP accepted"; fi
# AUD-140: Grafana may be framed only by the admin dashboard.
grep -q 'Content-Security-Policy "frame-ancestors https://testnet-admin.decentralchain.io"' <<<"${out}" || fail "grafana frame-ancestors"
# ECO-124: the scanner app owns its CSP; Caddy must emit only Grafana's frame-ancestors one.
[[ "$(grep -c 'Content-Security-Policy' <<<"${out}")" == 1 ]] || fail "scanner CSP must not be set by Caddy"
# Caddy metrics only on loopback; Grafana's /metrics not served publicly.
grep -qx 'http://127.0.0.1:2020 {' <<<"${out}" || fail "caddy metrics site missing"
metrics_block=$(awk '/^http:\/\/127\.0\.0\.1:2020 \{$/,/^\}$/' <<<"${out}")
grep -qE '^\s*bind 127\.0\.0\.1$' <<<"${metrics_block}" || fail "caddy metrics site not bound to loopback"
grep -qE '^\s*respond /metrics 404$' <<<"${out}" || fail "grafana /metrics exposed publicly"
# ECO-2493: testnet keeps the e2e exemption and the keyed /peers reads.
grep -qE '^\s*not header X-E2E-Bypass k-bypass$' <<<"${out}" || fail "testnet lost the e2e exemption"
grep -qE '^\s*header_up X-API-Key "k-node"$' <<<"${out}" || fail "testnet lost the keyed /peers reads"
# The renderer requires both keys for testnet.
if NODE_API_KEY=a SELF_IP=192.0.2.10 bash "${SUT}" "${TFVARS}" >/dev/null 2>&1; then fail "testnet: missing E2E_BYPASS_KEY accepted"; fi
if E2E_BYPASS_KEY=b SELF_IP=192.0.2.10 bash "${SUT}" "${TFVARS}" >/dev/null 2>&1; then fail "testnet: missing NODE_API_KEY accepted"; fi

# Stagenet and mainnet get neither, and need neither key. stagenet.tfvars is not in the repo yet,
# so a copy of the mainnet domains stands in for it.
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
cp "${ROOT}/terraform/mainnet.tfvars" "${tmp}/stagenet.tfvars"
for tf in "${tmp}/stagenet.tfvars" "${ROOT}/terraform/mainnet.tfvars"; do
  net="$(basename "${tf}" .tfvars)"
  bare="$(env -u NODE_API_KEY -u E2E_BYPASS_KEY SELF_IP=192.0.2.10 bash "${SUT}" "${tf}")" \
    || fail "${net}: render without keys failed"
  # Keys present in the environment must not reach the output either.
  keyed="$(NODE_API_KEY=k-node E2E_BYPASS_KEY=k-bypass SELF_IP=192.0.2.10 bash "${SUT}" "${tf}")"
  [[ "${bare}" == "${keyed}" ]] || fail "${net}: output depends on the keys"
  directives="$(grep -vE '^\s*#' <<<"${bare}")"
  if grep -q 'X-E2E-Bypass' <<<"${directives}"; then fail "${net}: X-E2E-Bypass matcher present"; fi
  if grep -qiE 'header_up[[:space:]]+X-API-Key|@protected' <<<"${directives}"; then fail "${net}: keyed /peers block present"; fi
  # The limits, denylist and log redaction stay.
  for zone in ds_per_ip ws_per_ip blocks_per_ip broadcast_per_ip api_per_ip utils_script_per_ip matcher_per_ip; do
    grep -q "zone ${zone}" <<<"${directives}" || fail "${net}: zone ${zone} missing"
  done
  for m in @admin_paths @admin_sign @admin_peers_write @wallet_write; do
    grep -qE "^\s*handle ${m} \{$" <<<"${directives}" || fail "${net}: node denylist handler ${m} missing"
  done
  grep -q 'request>headers>X-Api-Key delete' <<<"${directives}" || fail "${net}: log redaction missing"
done
# An unrecognised tfvars name is refused rather than given some network's rules.
cp "${ROOT}/terraform/testnet.tfvars" "${tmp}/other.tfvars"
if NODE_API_KEY=a E2E_BYPASS_KEY=b SELF_IP=192.0.2.10 bash "${SUT}" "${tmp}/other.tfvars" >/dev/null 2>&1; then fail "unknown network accepted"; fi
echo "PASS render-caddyfile"
