#!/usr/bin/env bash
# The ONE mapping from a workflow's network input to everything that differs by network.
# There is no default and no fallback: an unknown or empty network, or a network whose files
# are not in the repo yet, is refused.
#
# Usage: resolve-network.sh <testnet|stagenet|mainnet> [--deploy] [required-file...]
#   --deploy        refuse a network that carries clusters/<network>/NOT-ENABLED
#   required-file   refuse unless it exists ({net} is replaced by the network name)
# Prints KEY=VALUE lines for $GITHUB_OUTPUT.
set -euo pipefail

die() { echo "::error::resolve-network: $*" >&2; exit 1; }
ROOT="${INFRA_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

NET="${1-}"
case "${NET}" in
  testnet)  DEFAULT_IMAGE_REF=testnet-latest ;;
  # No floating tag is promoted automatically outside testnet: the caller names the build.
  stagenet) DEFAULT_IMAGE_REF= ;;
  mainnet)  DEFAULT_IMAGE_REF= ;;
  *) die "unknown network '${NET}' (expected testnet, stagenet or mainnet)" ;;
esac
shift

if [[ "${1-}" == "--deploy" ]]; then
  shift
  [[ ! -e "${ROOT}/clusters/${NET}/NOT-ENABLED" ]] \
    || die "${NET} is not enabled for deployment (clusters/${NET}/NOT-ENABLED)"
fi

for f in "$@"; do
  f="${f//\{net\}/${NET}}"
  [[ -f "${ROOT}/${f}" ]] || die "${NET} is not set up: ${f} does not exist"
done

cat <<OUT
network=${NET}
lke_label=dcc-peer-${NET}
tfvars=terraform/${NET}.tfvars
node_config_dir=node-config/${NET}
plugins_dir=plugins/${NET}
cluster_dir=clusters/${NET}
default_image_ref=${DEFAULT_IMAGE_REF}
OUT
