#!/usr/bin/env bash
# The per-network layout comes from one template, and only identity may differ. Run:
#   bash scripts/tests/render-networks.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
fresh() {
  rm -rf "${T:?}/r"; mkdir -p "${T}/r"
  cp -R "${ROOT}/scripts" "${ROOT}/templates" "${ROOT}/clusters" "${ROOT}/node-config" "${ROOT}/plugins" "${T}/r/"
}
check() { python3 "${T}/r/scripts/render-networks.py" --check >/dev/null 2>&1; }
edit() { sed -i.bak "$1" "${T}/r/$2" && rm -f "${T}/r/$2.bak"; }

python3 "${ROOT}/scripts/render-networks.py" --check >/dev/null || fail "committed files differ from the template"
fresh; check || fail "scratch copy"

# A behaviour difference in one network is refused, wherever it is made.
fresh; edit 's/feature-check-blocks-period = 5000/feature-check-blocks-period = 100/' node-config/stagenet/dcc.conf
if check; then fail "stagenet behaviour edit accepted"; fi
fresh; edit 's/port = 6868/port = 6862/' node-config/mainnet/dcc.conf
if check; then fail "mainnet port edit accepted"; fi
fresh; edit 's/replicas: 1/replicas: 2/' clusters/mainnet/apps/nodes.yaml
if check; then fail "mainnet manifest edit accepted"; fi
fresh; printf 'x' >> "${T}/r/plugins/stagenet/ext.jar"
if check; then fail "different plugin jar accepted"; fi
fresh; touch "${T}/r/clusters/stagenet/apps/extra.yaml"
if check; then fail "hand-added file accepted"; fi
# A values file cannot carry anything but identity.
fresh; edit 's/"CHAIN_ID_CHAR"/"MIN_BLOCK_TIME": "1s", "CHAIN_ID_CHAR"/' templates/networks/stagenet.json
if check; then fail "non-identity key accepted"; fi
fresh; edit 's/"GENESIS_BASE_TARGET": "5000"/"GENESIS_BASE_TARGET": "5000\\n average-block-delay = 1s"/' templates/networks/stagenet.json
if check; then fail "configuration smuggled in an identity value"; fi

# stagenet and mainnet: every differing line of the node config is an identity line.
other="$(diff "${ROOT}/node-config/stagenet/dcc.conf" "${ROOT}/node-config/mainnet/dcc.conf" | grep -E '^[<>]' \
  | grep -vE 'address-scheme-character|initial-base-target|timestamp = |signature = |recipient = |node-name = |"[0-9.]+:[0-9]+"|known-peers' || true)"
[[ -z "${other}" ]] || fail "non-identity difference between stagenet and mainnet: ${other}"

# Every mainnet (and stagenet) miner commits itself to each generation period: VPS node and generator pods.
for net in stagenet mainnet; do
  for f in "node-config/${net}/dcc.conf" "clusters/${net}/apps/nodes.yaml"; do
    miners="$(grep -cE '^ *miner \{' "${ROOT}/${f}")"
    committing="$(awk '/^ *miner \{/{m=1} m && /^ *self-commit-to-generation = yes$/{n++} m && /^ *\}/{m=0} END{print n+0}' "${ROOT}/${f}")"
    [[ "${miners}" -gt 0 && "${miners}" == "${committing}" ]] || fail "${f}: ${committing}/${miners} miner blocks set self-commit-to-generation = yes"
  done
done

# Neither new network can be picked up by a live Flux or deployed by a workflow.
for net in stagenet mainnet; do
  [[ -f "${ROOT}/clusters/${net}/NOT-ENABLED" ]] || fail "clusters/${net}/NOT-ENABLED missing"
  if compgen -G "${ROOT}/clusters/${net}/flux-system/gotk-*.yaml" >/dev/null; then fail "${net} has Flux sync manifests"; fi
  if compgen -G "${ROOT}/clusters/${net}/apps/*.secret.yaml" >/dev/null; then fail "${net} has Secrets"; fi
  if grep -rn "clusters/${net}" "${ROOT}/clusters/testnet"; then fail "the live testnet cluster references ${net}"; fi
  if bash "${ROOT}/scripts/resolve-network.sh" "${net}" --deploy >/dev/null 2>&1; then fail "${net} is deployable"; fi
done
grep -qx '  path: ./clusters/testnet' "${ROOT}/clusters/testnet/flux-system/gotk-sync.yaml" || fail "testnet Flux path changed"
echo "PASS render-networks"
