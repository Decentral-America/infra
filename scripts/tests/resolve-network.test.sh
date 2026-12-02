#!/usr/bin/env bash
# The network mapping refuses instead of falling back, and no workflow falls through to mainnet.
# Run: bash scripts/tests/resolve-network.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="${ROOT}/scripts/resolve-network.sh"
W="${ROOT}/.github/workflows"
fail() { echo "FAIL: $*" >&2; exit 1; }
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
run() { INFRA_ROOT="${T}" bash "${S}" "$@" 2>/dev/null; }

for net in testnet stagenet mainnet; do
  out="$(run "${net}")" || fail "${net} refused"
  grep -qx "network=${net}" <<<"${out}" || fail "${net}: wrong network"
  grep -qx "lke_label=dcc-peer-${net}" <<<"${out}" || fail "${net}: wrong LKE label"
  grep -qx "node_config_dir=node-config/${net}" <<<"${out}" || fail "${net}: wrong node-config dir"
done
run testnet | grep -qx 'default_image_ref=testnet-latest' || fail "testnet default image ref"
for net in stagenet mainnet; do
  run "${net}" | grep -qx 'default_image_ref=' || fail "${net} must have no floating default image"
done
for bad in '' Mainnet main prod 'testnet ' devnet; do
  if run "${bad}" >/dev/null; then fail "accepted '${bad}'"; fi
done
if run >/dev/null; then fail "accepted a missing argument"; fi

mkdir -p "${T}/terraform" "${T}/clusters/stagenet"
touch "${T}/terraform/testnet.tfvars" "${T}/clusters/stagenet/NOT-ENABLED"
run testnet 'terraform/{net}.tfvars' >/dev/null || fail "present file refused"
if run stagenet 'terraform/{net}.tfvars' >/dev/null; then fail "missing file accepted (would borrow another network's)"; fi
if run stagenet --deploy >/dev/null; then fail "NOT-ENABLED network accepted for deploy"; fi
run stagenet >/dev/null || fail "NOT-ENABLED must only block --deploy"
run testnet --deploy >/dev/null || fail "testnet deploy refused"

# Every MAINNET_ secret is selected only behind an explicit network == 'mainnet' test.
bad="$(grep -nE 'secrets\.MAINNET_' "${W}"/*.yml | grep -E 'secrets\.MAINNET_' \
  | grep -vE "network == 'mainnet' && secrets\.MAINNET_|MAINNET_DEPLOY_[A-Z_]+: +\{ required: false \}" || true)"
[[ -z "${bad}" ]] || fail "unguarded MAINNET_ secret (an else-mainnet fallback): ${bad}"
# The parameterised workflows take a network and hardcode none.
for f in update-caddy deploy-node-config update-node-image pin-node-image-digest bootstrap-flux deploy-monitoring-stack verify-api-keys; do
  grep -qE '^      network:' "${W}/${f}.yml" || fail "${f}.yml has no network input"
  grep -q 'resolve-network.sh' "${W}/${f}.yml" || fail "${f}.yml does not use resolve-network.sh"
  if grep -nE '^ +environment: +(testnet|stagenet|mainnet)$|(node-config|plugins|clusters)/testnet' "${W}/${f}.yml" | grep -vE '^[0-9]+: *#'; then
    fail "${f}.yml still hardcodes a network (see above)"
  fi
done
echo "PASS resolve-network"
