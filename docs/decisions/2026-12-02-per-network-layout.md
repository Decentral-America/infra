# Per-network layout from one template (ECO-2139)

Date: 2026-12-02.

## Options
1. Copy `node-config/testnet`, `plugins/testnet` and `clusters/testnet` per network and diff them in CI.
2. Render all three networks from one template; networks supply identity values only.
3. Kustomize overlays (covers the manifests, not `dcc.conf` or the plugin jars).

## Choice
Option 2: `templates/` plus `scripts/render-networks.py`. `--check` runs in CI and fails on any hand edit,
extra file or non-identity difference.

Where testnet and mainnet differ in behaviour, stagenet takes the mainnet value (the `production`
profile): activation periods (5000/4000), pre-activated features, `min-asset-info-update-interval`,
block delay, and the other `#@if production` blocks in `templates/network/`. Identity values are the
keys listed in `IDENTITY` in the script (chain id, genesis, seed peers, node IPs, API key hashes), and the
image pin in `node-config/<net>/vps-image.env`.

## Reason
Stagenet exists to rehearse mainnet, so it must run mainnet behaviour. A single template makes drift
impossible to merge without a visible template change.

## Consequences
- Edit `templates/`, then run `scripts/render-networks.py --write`; do not edit rendered files.
- Testnet keeps its own behaviour through the `testnet` profile; its rendered files are unchanged.
- The mainnet render replaces nothing live: `clusters/mainnet` and `clusters/stagenet` are layouts only.

## Before enabling a network
- Generate stagenet genesis (signature, transactions, seed peers).
- Set node IPs and API key hashes.
- Validate the image digest for that network.
- Add SOPS Secrets and Flux components for that network (never reuse testnet keys).
- Review the production profile against the legacy mainnet configuration.
- Remove `clusters/<net>/NOT-ENABLED`.

## Stagenet hosting (ECO-2491, decided 2026-12-23)
Stagenet is hosted the same way as testnet: one Linode VPS plus an LKE cluster. This replaces the earlier
plan of four plain VPSes. No four-VPS path exists in `terraform/` or `templates/network/clusters/`.

Values for `terraform/stagenet.tfvars`, mirrored from `terraform/testnet.tfvars`:

| Variable | Value |
|---|---|
| `linode_type` | `g6-standard-4` |
| `lke_enabled` | `true` |
| `lke_node_type` | `g6-standard-4` |
| `lke_node_count` | `1` |
| `lke_ha` | `false` |

`tofu plan` for the stagenet workspace proves the layout when stagenet is provisioned.
