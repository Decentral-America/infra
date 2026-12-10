#!/usr/bin/env bash
# Point every testnet config that hardcodes the LKE worker's public IP at a new IP
# (after an LKE worker recycle, see clusters/testnet/RUNBOOK.md Scenario A).
# Rewrites templates/networks/testnet.json (LKE_NODE_IP) and the template comments that name the
# address, then renders node-config/testnet and clusters/testnet (declared-address x3,
# blacklist-exempt, StatefulSet checksum/config annotations so Kubernetes rolls the pods).
#
# Usage (from anywhere): scripts/set-lke-node-ip.sh <new-ipv4>
set -euo pipefail
NEW="${1:?usage: set-lke-node-ip.sh <new-ipv4>}"
[[ "${NEW}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "set-lke-node-ip: not an IPv4 address: ${NEW}" >&2; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
NODES=clusters/testnet/apps/nodes.yaml
MAIN_CONF=node-config/testnet/dcc.conf
VALUES=templates/networks/testnet.json

OLD="$(sed -nE 's/.*"LKE_NODE_IP": "([0-9.]+)".*/\1/p' "${VALUES}")"
[[ -n "${OLD}" ]] || { echo "set-lke-node-ip: cannot find LKE_NODE_IP in ${VALUES}" >&2; exit 1; }
if [[ "${OLD}" == "${NEW}" ]]; then echo "set-lke-node-ip: already ${NEW}"; exit 0; fi

OLD_RE="${OLD//./\\.}"
while IFS= read -r f; do
  sed -i.bak -E "s/(^|[^0-9.])${OLD_RE}([^0-9]|$)/\\1${NEW}\\2/g" "${f}"
  rm -f "${f}.bak"
done < <(grep -rlF "${OLD}" "${VALUES}" templates/network)
python3 scripts/render-networks.py --write
if grep -qF "${OLD}" "${NODES}" "${MAIN_CONF}"; then
  echo "set-lke-node-ip: ${OLD} still present after rewrite" >&2; exit 1
fi
python3 scripts/config-checksums.py --check
echo "set-lke-node-ip: ${OLD} -> ${NEW} in ${VALUES}, ${NODES} and ${MAIN_CONF}"
