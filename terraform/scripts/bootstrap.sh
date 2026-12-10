#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# DCC Backend Bootstrap StackScript (Debian 12)
#
# Runs on first boot via Linode StackScript. Idempotent -- safe to re-run.
# UDF variables are injected by OpenTofu at instance creation time.
#
# <UDF name="DEPLOY_PUBLIC_KEY" label="Deploy SSH public key" />
# <UDF name="NETWORK"           label="Network name (mainnet/stagenet/testnet)" />
# <UDF name="CHAIN_ID"          label="DCC chain ID (63/83/33)" />
# <UDF name="POSTGRES_HOST"     label="PostgreSQL host" default="localhost" />
# <UDF name="POSTGRES_PORT"     label="PostgreSQL port" default="5432" />
# <UDF name="POSTGRES_USER"     label="PostgreSQL user" default="dcc" />
# <UDF name="POSTGRES_DATABASE" label="PostgreSQL database name" default="" />
# <UDF name="DEFAULT_MATCHER"   label="DCC matcher blockchain address" />
# <UDF name="RATE_PAIR_ACCEPTANCE_VOLUME_THRESHOLD" label="Rate pair acceptance volume threshold (must be > 0 for data-service)" default="1" />
# <UDF name="RATE_THRESHOLD_ASSET_ID" label="Rate threshold asset ID" default="DCC" />
# <UDF name="BLOCKCHAIN_UPDATES_URL" label="DCC node Blockchain Updates gRPC URL (e.g. grpc://localhost:6881)" />
# <UDF name="SCANNER_DOMAIN"      label="Scanner/block-explorer domain for Caddy TLS" default="" />
# <UDF name="DATA_SERVICE_DOMAIN" label="Data-service API domain for Caddy TLS" default="" />
# <UDF name="WEBSOCKET_DOMAIN"    label="WebSocket API domain for Caddy TLS (wss://)" default="" />
# <UDF name="NODE_DOMAIN"         label="DCC node REST API domain for Caddy TLS" default="" />
# <UDF name="MATCHER_DOMAIN"      label="DCC matcher REST API domain for Caddy TLS" default="" />
# <UDF name="ACME_EMAIL"          label="ACME/Let's Encrypt email for TLS cert expiry alerts (optional)" default="" />
#
# SENSITIVE SECRETS ARE NOT ACCEPTED VIA UDF.
# POSTGRES_PASSWORD, MAIN_NODE_WALLET_SEED, MAIN_NODE_WALLET_PASSWORD,
# MATCHER_ACCOUNT_PASSWORD, MATCHER_API_KEY_HASH
# are all injected post-boot via SSH push (SOPS-encrypted secrets file)
# by the provision.yml workflow. They never transit Linode infrastructure.
# ----------------------------------------------------------------------------
set -euo pipefail

# -- Logging ------------------------------------------------------------------
# Redirect stdout/stderr to bootstrap.log. The log is restricted to root:adm
# (mode 0640) because credential-related commands may echo sensitive values.
# We use `set +x` before credential operations as an additional safeguard.
exec > >(tee /var/log/bootstrap.log) 2>&1
chmod 640 /var/log/bootstrap.log

echo "[bootstrap] Starting DCC backend node bootstrap for network: $NETWORK"

# Suppress all dpkg/debconf interactive prompts -- required for unattended
# operation. Without this, apt-get upgrade blocks on config file conflicts
# (e.g. openssh-server sshd_config updates) and hangs indefinitely.
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

# -- System updates ------------------------------------------------------------
install -m 0755 -d /etc/apt/keyrings
apt-get update -qq
# --force-confnew: always install the package maintainer's latest config.
# bootstrap.sh then applies our hardening on top via sed -- so we get
# upstream security patches AND our customisations.
apt-get upgrade -y -qq \
  -o Dpkg::Options::="--force-confnew"
apt-get install -y -qq \
  curl \
  ca-certificates \
  gnupg \
  lsb-release

# -- PostgreSQL 18 via PGDG ----------------------------------------------------
# Use the official PGDG repo for PostgreSQL 18 (EOL Nov 2030).
# Debian 12 ships PG15 (EOL Nov 2027) by default -- not enterprise-grade longevity.
curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
  | gpg --dearmor -o /etc/apt/keyrings/pgdg.gpg
chmod a+r /etc/apt/keyrings/pgdg.gpg

echo "deb [arch=$(dpkg --print-architecture) \
  signed-by=/etc/apt/keyrings/pgdg.gpg] \
  https://apt.postgresql.org/pub/repos/apt \
  $(lsb_release -cs)-pgdg main" \
  > /etc/apt/sources.list.d/pgdg.list

apt-get update -qq
# Pin the exact PGDG package version (verified against apt.postgresql.org's
# bookworm-pgdg Packages index at the time this was written) so this
# provisioning script doesn't silently pull whatever happens to be current
# when a new server is stood up. Bump deliberately, not implicitly.
apt-get install -y -qq postgresql-18=18.6-1.pgdg12+2 postgresql-client-18=18.6-1.pgdg12+2

# -- Docker --------------------------------------------------------------------
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg \
  | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) \
  signed-by=/etc/apt/keyrings/docker.gpg] \
  https://download.docker.com/linux/debian \
  $(lsb_release -cs) stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin

systemctl enable --now docker

# -- Automatic security updates -----------------------------------------------
# Applies security-only OS patches automatically.
# Reboots are intentionally suppressed -- we control restarts via deploys.
apt-get install -y -qq unattended-upgrades apt-listchanges
dpkg-reconfigure -f noninteractive unattended-upgrades
cat > /etc/apt/apt.conf.d/52dcc-settings << 'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
systemctl enable --now unattended-upgrades
echo "[bootstrap] Unattended security upgrades enabled (reboot suppressed)"

# -- Deploy user ---------------------------------------------------------------
if ! id -u deploy &>/dev/null; then
  useradd -m -s /bin/bash deploy
fi

usermod -aG docker deploy

# Grant deploy user passwordless sudo for CI/CD operations.
# Scope is intentionally broad for a deploy user -- access is gated by
# SSH key-only authentication (PasswordAuthentication no, AllowUsers deploy).
echo "deploy ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/deploy
chmod 440 /etc/sudoers.d/deploy
visudo -cf /etc/sudoers.d/deploy \
  || { echo "[bootstrap] FATAL: sudoers syntax error"; exit 1; }

install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
# Idempotent: append only if key not already present (avoid duplicates on re-run)
grep -qF "$DEPLOY_PUBLIC_KEY" /home/deploy/.ssh/authorized_keys 2>/dev/null \
  || echo "$DEPLOY_PUBLIC_KEY" >> /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys
chown deploy:deploy /home/deploy/.ssh/authorized_keys

# -- SSH hardening (CIS Debian 12 Benchmark v1.1.0 + Mozilla Modern) ----------
#
# We write to /etc/ssh/sshd_config.d/99-dcc-hardening.conf (a drop-in file)
# rather than modifying sshd_config directly with sed. This approach:
#   1. Survives openssh-server package upgrades without dpkg conflict prompts
#      (the root cause of the interactive dialog that blocked bootstrap)
#   2. Is auditable -- all hardening in one place, not scattered across sed calls
#   3. Takes precedence over sshd_config (Include directive runs alphabetically,
#      99-* always wins over defaults)
#
# Algorithm choices:
#   Ciphers:       chacha20-poly1305 first (no AES timing side-channel),
#                  AES-GCM (authenticated), AES-CTR (counter mode). No CBC.
#   KexAlgorithms: - prefix removes weak algorithms while preserving the full
#                  default list -- including sntrup761x25519-sha512 (post-quantum
#                  hybrid, default since OpenSSH 9.0 on Debian 12 / 9.2p1).
#                  Removes NIST ECDH curves and group14 (2048-bit, weak for 2026).
#   MACs:          ETM (Encrypt-then-MAC) variants first; non-ETM as fallback.
#                  Removes SHA-1 and UMAC-64.

cat > /etc/ssh/sshd_config.d/99-dcc-hardening.conf << 'SSHEOF'
# DCC backend node SSH hardening
# CIS Debian 12 Benchmark v1.1.0 + Mozilla OpenSSH Modern (2025)

# -- Access control -----------------------------------------------------------
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers deploy

# -- Session limits -----------------------------------------------------------
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 0

# -- Disable unused features --------------------------------------------------
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
PermitUserEnvironment no
Compression no
PrintMotd no

# -- Cryptographic algorithm hardening ----------------------------------------
# Ciphers: no CBC mode, no legacy ciphers
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr

# KexAlgorithms: remove weak algorithms via - prefix, preserve PQ hybrid
# (sntrup761x25519-sha512@openssh.com is default on OpenSSH 9.2p1 / Debian 12)
KexAlgorithms -ecdh-sha2-nistp256,-ecdh-sha2-nistp384,-ecdh-sha2-nistp521,-diffie-hellman-group14-sha256,-diffie-hellman-group14-sha1,-diffie-hellman-group1-sha1

# MACs: ETM (Encrypt-then-MAC) variants preferred; remove SHA-1 and UMAC-64
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-512,hmac-sha2-256

# HostKeyAlgorithms: prefer Ed25519 (modern, fast), keep RSA for compatibility
HostKeyAlgorithms ssh-ed25519,ssh-ed25519-cert-v01@openssh.com,rsa-sha2-512,rsa-sha2-256
SSHEOF

chmod 600 /etc/ssh/sshd_config.d/99-dcc-hardening.conf

# Filter out weak Diffie-Hellman moduli (< 3072 bits) from /etc/ssh/moduli
# This hardens the diffie-hellman-group-exchange-sha256 key exchange
awk '$5 >= 3071' /etc/ssh/moduli > /tmp/moduli.safe \
  && mv /tmp/moduli.safe /etc/ssh/moduli \
  && echo "[bootstrap] DH moduli filtered: only >= 3072-bit groups retained"

if sshd -t; then
  systemctl restart sshd
else
  echo "[bootstrap] FATAL: sshd config test failed -- check /etc/ssh/sshd_config.d/99-dcc-hardening.conf"
  exit 1
fi
echo "[bootstrap] SSH hardened: CIS Debian 12 + Mozilla Modern profile applied via drop-in"

# -- fail2ban (SSH brute-force protection) ------------------------------------
apt-get install -y -qq fail2ban python3-systemd
# SSH jail: 5 failures in 10 min -> 1-hour ban.
cat > /etc/fail2ban/jail.d/sshd.conf << 'EOF'
[sshd]
enabled  = true
port     = ssh
filter   = sshd
# Debian 12 logs sshd to the systemd journal; there is no /var/log/auth.log. With logpath set to it the
# jail failed to start ("Have not found any log file for sshd jail") and fail2ban stayed down from the
# 2026-10-04 restore until 2026-10-10. Needs python3-systemd (installed below).
backend  = systemd
maxretry = 5
bantime  = 3600
findtime = 600
EOF
systemctl enable --now fail2ban
echo "[bootstrap] fail2ban enabled: SSH jail active (5 retries / 10 min -> 1 h ban)"

# -- Host firewall (nftables, ENFORCING; AUD-052, ECO-110) ---------------------
# Defense in depth behind the Linode Cloud Firewall: policy drop on INPUT except
# 22/80/443/6868 tcp, 443 udp, ICMP, loopback and Docker bridges. Own table
# (inet dcc_host) only. NEVER enable Debian's nftables.service: its
# /etc/nftables.conf starts with `flush ruleset`, which would delete Docker's and
# fail2ban's rules. The ruleset is syntax-checked before it is enabled.
apt-get install -y -qq nftables
install -d -m 755 /etc/dcc
curl -fsSL "https://raw.githubusercontent.com/Decentral-America/infra/main/host/nftables/dcc-host.nft" \
  -o /etc/dcc/dcc-host.nft
chmod 644 /etc/dcc/dcc-host.nft
curl -fsSL "https://raw.githubusercontent.com/Decentral-America/infra/main/host/systemd/dcc-host-firewall.service" \
  -o /etc/systemd/system/dcc-host-firewall.service
chmod 644 /etc/systemd/system/dcc-host-firewall.service
nft -c -f /etc/dcc/dcc-host.nft \
  || { echo "[bootstrap] FATAL: /etc/dcc/dcc-host.nft failed nft -c"; exit 1; }
systemctl daemon-reload
systemctl enable --now dcc-host-firewall.service
nft list table inet dcc_host >/dev/null \
  || { echo "[bootstrap] FATAL: table inet dcc_host not loaded"; exit 1; }
echo "[bootstrap] Host firewall enabled: dcc-host-firewall.service (table inet dcc_host)"

# -- Directory structure -------------------------------------------------------
install -d -m 755 -o deploy -g deploy \
  /opt/dcc/compose \
  /opt/dcc/secrets \
  "/opt/dcc/data/node-wallet-${NETWORK}" \
  "/opt/dcc/data/matcher-${NETWORK}" \
  "/opt/dcc/config/matcher-${NETWORK}" \
  "/opt/dcc/config/node-${NETWORK}" \
  /opt/dcc/caddy

# -- External Docker volumes ---------------------------------------------------
# Declared as external in compose files so the volume name is independent of
# the compose project name. Compose-managed volumes are named {project}_{vol},
# so changing --project-name orphans the data. Pre-creating them here with a
# fixed name prevents data loss if the project name ever changes.
docker volume create "node-state-${NETWORK}" 2>/dev/null || true
echo "[bootstrap] External Docker volumes created for ${NETWORK}"

# -- Node network config placeholder ------------------------------------------
# node-scala's entrypoint.sh only injects wallet secrets (DCC_WALLET_SEED,
# DCC_WALLET_PASSWORD) when /etc/dcc/dcc.conf exists. Write a minimal placeholder
# so the file exists at boot. The deploy-container.yml workflow overwrites this
# with the full genesis/chain config from infra/node-config/<network>/dcc.conf
# before starting the container on every deploy.
# This placeholder alone is not sufficient to run the node -- it intentionally
# fails fast with a clear error if deployed without the CI push step.
printf '# Placeholder -- deploy-container.yml will overwrite this before docker compose up.\n' \
  > "/opt/dcc/config/node-${NETWORK}/dcc.conf"
chmod 644 "/opt/dcc/config/node-${NETWORK}/dcc.conf"
echo "[bootstrap] Node config placeholder written: /opt/dcc/config/node-${NETWORK}/dcc.conf"

# Scripts directory: root-owned, executable by the system cron subsystem.
install -d -m 755 /opt/dcc/scripts

# -- Network-specific public endpoints ----------------------------------------
# These are public URLs -- not secrets, but network-dependent config.
case "$NETWORK" in
  mainnet)
    DCC_NODE_URL="https://mainnet-node.decentralchain.io"
    DCC_MATCHER_URL="https://mainnet-matcher.decentralchain.io/matcher"
    DCC_DATA_SERVICE_URL="https://data-service.decentralchain.io/v0"
    ;;
  stagenet)
    DCC_NODE_URL="https://stagenet-node.decentralchain.io"
    DCC_MATCHER_URL="https://stagenet-matcher.decentralchain.io/matcher"
    DCC_DATA_SERVICE_URL="https://stagenet-data-service.decentralchain.io/v0"
    ;;
  testnet)
    DCC_NODE_URL="https://testnet-node.decentralchain.io"
    DCC_MATCHER_URL="https://testnet-matcher.decentralchain.io/matcher"
    DCC_DATA_SERVICE_URL="https://testnet-data-service.decentralchain.io/v0"
    ;;
esac

# -- Server secrets file (non-sensitive values only) ---------------------------
# Sensitive values (PGPASSWORD, DCC_WALLET_SEED, DCC_WALLET_PASSWORD,
# MATCHER_ACCOUNT_PASSWORD, MATCHER_API_KEY_HASH) are
# NOT written here. They are appended by the SSH push step in provision.yml
# using SOPS-decrypted secrets. This file is safe to create with UDF values.
set +x 2>/dev/null || true
{
  printf '# DecentralChain %s runtime config -- non-sensitive values\n' "${NETWORK}"
  printf '# Sensitive values are appended by provision.yml SSH push (SOPS).\n'
  printf '# DO NOT store this file in version control.\n'
  printf 'NETWORK=%s\n'                                "${NETWORK}"
  printf 'BPS_CHAIN_ID=%s\n'                           "${CHAIN_ID}"
  printf '# PostgreSQL connection (password appended by SSH push)\n'
  printf 'PGHOST=%s\n'                                 "${POSTGRES_HOST}"
  printf 'PGPORT=%s\n'                                 "${POSTGRES_PORT}"
  printf 'PGDATABASE=%s\n'                             "${POSTGRES_DATABASE}"
  printf 'PGUSER=%s\n'                                 "${POSTGRES_USER}"
  # BPS (blockchain-postgres-sync) reads Postgres config with POSTGRES__ prefix
  # via envy::prefixed("POSTGRES__"). Mirror the same values under that prefix.
  printf 'POSTGRES__HOST=%s\n'                         "${POSTGRES_HOST}"
  printf 'POSTGRES__PORT=%s\n'                         "${POSTGRES_PORT}"
  printf 'POSTGRES__DATABASE=%s\n'                     "${POSTGRES_DATABASE}"
  printf 'POSTGRES__USER=%s\n'                         "${POSTGRES_USER}"
  printf '# DCC public endpoints\n'
  printf 'DCC_NODE_URL=%s\n'                           "${DCC_NODE_URL}"
  printf 'DCC_MATCHER_URL=%s\n'                        "${DCC_MATCHER_URL}"
  printf 'DCC_DATA_SERVICE_URL=%s\n'                   "${DCC_DATA_SERVICE_URL}"
  printf 'BPS_BLOCKCHAIN_UPDATES_URL=%s\n'             "${BLOCKCHAIN_UPDATES_URL}"
  printf 'DEFAULT_MATCHER=%s\n'                        "${DEFAULT_MATCHER}"
  printf 'RATE_PAIR_ACCEPTANCE_VOLUME_THRESHOLD=%s\n'  "${RATE_PAIR_ACCEPTANCE_VOLUME_THRESHOLD}"
  printf 'RATE_THRESHOLD_ASSET_ID=%s\n'                "${RATE_THRESHOLD_ASSET_ID}"
} > "/opt/dcc/secrets/${NETWORK}.env"

chmod 640 "/opt/dcc/secrets/${NETWORK}.env"
chown root:deploy "/opt/dcc/secrets/${NETWORK}.env"
echo "[bootstrap] Non-sensitive config written to /opt/dcc/secrets/${NETWORK}.env"
echo "[bootstrap] Awaiting SSH push for sensitive secrets (PGPASSWORD, wallet seed, matcher credentials)"

# -- Matcher network-specific config ------------------------------------------
# The DEX matcher image includes this file via:
#   include "/var/lib/decentralchain-dex/config/local.conf"
# in dex.conf. The file is bind-mounted from /opt/dcc/config/matcher-<NETWORK>/.
#
# gRPC targets point to node-scala running on the same host.
# Port 6887 = DEX extension; 6881 = BlockchainUpdates extension.
#
# address-scheme-character: single byte that encodes the network.
# DCC mainnet=63='?', stagenet=83='S', testnet=33='!'.
case "$CHAIN_ID" in
  63) ADDR_SCHEME="?" ;;   # mainnet
  83) ADDR_SCHEME="S" ;;   # stagenet
  33) ADDR_SCHEME="!" ;;   # testnet
  *)  ADDR_SCHEME="D" ;;   # devnet / unknown -- fail loudly at matcher startup
esac

# Fail-closed matcher config skeleton. The matcher's built-in default is in-mem
# storage with an EMPTY seed, i.e. KeyPair(empty) that anyone can derive, so it
# must never start on defaults. This skeleton points account storage at a file
# that does not exist: the matcher refuses to start until push-secrets.yml
# writes the real local.conf (scripts/render-matcher-local-conf.sh).
{
  printf '# DecentralChain DEX Matcher local config -- FAIL-CLOSED skeleton written by bootstrap\n'
  printf '# Network: %s  Chain ID: %s\n' "${NETWORK}" "${CHAIN_ID}"
  printf '# push-secrets.yml replaces this file (scripts/render-matcher-local-conf.sh).\n'
  printf 'dcc.dex {\n'
  printf '  address-scheme-character = "%s"\n' "${ADDR_SCHEME}"
  printf '  account-storage.type = "encrypted-file"\n'
  printf '  account-storage.encrypted-file.path = "/var/lib/decentralchain-dex/NO-KEY-UNTIL-PUSH-SECRETS"\n'
  printf '  account-storage.encrypted-file.password = "none"\n'
  printf '}\n'
} > "/opt/dcc/config/matcher-${NETWORK}/local.conf"

chmod 640 "/opt/dcc/config/matcher-${NETWORK}/local.conf"
chown root:113 "/opt/dcc/config/matcher-${NETWORK}/local.conf"

# -- PostgreSQL setup ----------------------------------------------------------
systemctl enable --now postgresql

# Create the dcc role with a TEMPORARY random password.
# The real POSTGRES_PASSWORD (from SOPS) is set by the SSH push step in
# provision.yml immediately after bootstrap completes, before any service starts.
# The temp password is never stored, transmitted, or logged.
set +x 2>/dev/null || true
TEMP_POSTGRES_PASS=$(openssl rand -hex 32)
sudo -u postgres psql -c "
  DO \$\$
  BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'dcc') THEN
      CREATE ROLE dcc LOGIN PASSWORD '${TEMP_POSTGRES_PASS}';
    END IF;
  END
  \$\$;
" >/dev/null 2>&1
TEMP_POSTGRES_PASS=""
unset TEMP_POSTGRES_PASS

# The indexing database BPS writes and data-service reads (PGDATABASE /
# POSTGRES__DATABASE above). Nothing uses a dcc_<network> database.
sudo -u postgres psql -tc \
  "SELECT 1 FROM pg_database WHERE datname = '${POSTGRES_DATABASE}'" \
  | grep -q 1 || \
  sudo -u postgres createdb -O dcc "${POSTGRES_DATABASE}"

# Least-privilege roles (ECO-2119). dcc_ro: data-service, read only. dcc_pairs: the data-service
# pairs daemon, read plus write of the `pairs` table only. Both start with a TEMPORARY random
# password that is never stored or logged; push-secrets (DCC_RO_PASSWORD / DCC_PAIRS_PASSWORD, SOPS)
# sets the real one. Roles are cluster-wide and survive DROP DATABASE; the per-database grants do
# not, so the BPS migration 2026-12-02-000001_service_role_grants re-applies them after any reset.
set +x 2>/dev/null || true
for ROLE in dcc_ro dcc_pairs; do
  TEMP_ROLE_PASS=$(openssl rand -hex 32)
  sudo -u postgres psql -v ON_ERROR_STOP=1 -v role="${ROLE}" -v pw="${TEMP_ROLE_PASS}" >/dev/null <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'role', :'pw')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role')
\gexec
SQL
  TEMP_ROLE_PASS=""
  unset TEMP_ROLE_PASS
done
# Grants and default privileges inside the indexing database. Default privileges apply to tables
# later created by dcc (the BPS migrations), so a fresh network needs no manual grant.
sudo -u postgres psql -v ON_ERROR_STOP=1 -d "${POSTGRES_DATABASE}" >/dev/null <<'SQL'
GRANT USAGE ON SCHEMA public TO dcc_ro, dcc_pairs;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO dcc_ro, dcc_pairs;
ALTER DEFAULT PRIVILEGES FOR ROLE dcc IN SCHEMA public GRANT SELECT ON TABLES TO dcc_ro, dcc_pairs;
-- The pairs daemon truncates and refills `pairs` (it does not exist yet on a fresh database; the
-- BPS migration grants the write privileges once it does).
DO $$
BEGIN
  IF to_regclass('public.pairs') IS NOT NULL THEN
    GRANT INSERT, UPDATE, DELETE, TRUNCATE ON public.pairs TO dcc_pairs;
  END IF;
END
$$;
SQL
echo "[bootstrap] PostgreSQL roles dcc_ro and dcc_pairs created with grants and default privileges"

# Admin dashboard operational database (load test history, future admin metadata).
# Kept separate from the blockchain indexing database to avoid mixing concerns.
sudo -u postgres psql -tc \
  "SELECT 1 FROM pg_database WHERE datname = 'admin_${NETWORK}'" \
  | grep -q 1 || \
  sudo -u postgres createdb -O dcc "admin_${NETWORK}"

# -- PostgreSQL hardening (Audit P6 LOW-3) ------------------------------------
# Enforce scram-sha-256 instead of md5 for password hashing.
# Enable connection logging for security audit trail.
sudo -u postgres psql -c "ALTER SYSTEM SET password_encryption = 'scram-sha-256';" >/dev/null 2>&1
sudo -u postgres psql -c "ALTER SYSTEM SET log_connections = on;" >/dev/null 2>&1
sudo -u postgres psql -c "ALTER SYSTEM SET log_disconnections = on;" >/dev/null 2>&1
systemctl reload postgresql
echo "[bootstrap] PostgreSQL hardened: scram-sha-256, connection logging enabled"

# -- Daily Postgres backup to R2 (DR.md, ECO-85) -------------------------------
# bps_<network> and admin_<network> are dumped (pg_dump -Fc as the postgres OS user,
# peer auth) by scripts/pg-backup.sh, run daily by dcc-pg-backup@<network>.timer, and
# uploaded through the Cloudflare Worker dcc-ops-monitor (PUT /backup/<name>), which
# stores them in R2 and keeps the newest 7 per database. No S3 credentials exist on
# the host. Peer re-sync alone did not survive the 2026-10-01 account-level loss, so
# the off-account copy is required (the 2026-10-07 "no testnet backups" decision is
# superseded, DR.md).
# BACKUP_WORKER_URL / BACKUP_UPLOAD_TOKEN live in /opt/dcc/secrets/backup-<network>.env
# (600 root), written by the SOPS secrets push; until it exists the job fails loudly
# (journal + log) and its dcc_backup_last_success_timestamp_seconds metric never appears.
# curl (>= 7.55, for -H @file) is what uploads; awscli is kept only for scripts/chain-snapshot.sh
# (S3 API; its schedule and credentials are still an Operator decision, DR.md section 3).
apt-get install -y -qq awscli
install -d -m 750 /var/log/dcc
install -d -m 700 /var/backups/dcc
install -d -m 755 /var/lib/node_exporter/textfile
curl -fsSL "https://raw.githubusercontent.com/Decentral-America/infra/main/scripts/pg-backup.sh" \
  -o /opt/dcc/scripts/pg-backup.sh.tmp
install -m 0755 -o root -g root /opt/dcc/scripts/pg-backup.sh.tmp /opt/dcc/scripts/pg-backup.sh
rm -f /opt/dcc/scripts/pg-backup.sh.tmp
for unit in dcc-pg-backup@.service dcc-pg-backup@.timer; do
  curl -fsSL "https://raw.githubusercontent.com/Decentral-America/infra/main/host/systemd/${unit}" \
    -o "/etc/systemd/system/${unit}"
  chmod 644 "/etc/systemd/system/${unit}"
done
systemctl daemon-reload
systemctl enable --now "dcc-pg-backup@${NETWORK}.timer"
echo "[bootstrap] Daily Postgres backup timer enabled: dcc-pg-backup@${NETWORK}.timer"

# -- GHCR authentication for docker pull --------------------------------------
# GHCR login is handled per-deploy in deploy-container.yml by passing
# GHCR_TOKEN via appleboy/ssh-action envs: parameter. Nothing to configure here.

# -- Caddy TLS reverse proxy --------------------------------------------------
# Caddy terminates HTTPS for scanner (-> localhost:3000) and data-service
# (-> localhost:8080). Certificates are obtained automatically from Let's Encrypt.
# SCANNER_DOMAIN and DATA_SERVICE_DOMAIN are optional UDF variables.
# If neither is set, Caddy is not configured (services are reachable via SSH
# tunnel or internal network only).
if [[ -n "${SCANNER_DOMAIN:-}" ]] || [[ -n "${DATA_SERVICE_DOMAIN:-}" ]] || [[ -n "${WEBSOCKET_DOMAIN:-}" ]] || [[ -n "${NODE_DOMAIN:-}" ]] || [[ -n "${MATCHER_DOMAIN:-}" ]]; then

  # -- Write Caddyfile --------------------------------------------------------
  # Using printf (not heredoc) to safely embed UDF variables that may contain
  # special characters (same rationale as the secrets file above).
  {
    printf '# Generated by DCC bootstrap -- do not edit manually\n'
    printf '{\n'
    # Restrict admin API to a Unix socket -- prevents network-accessible config
    # manipulation. Healthcheck uses the socket via curl --unix-socket.
    # (Audit P6 HIGH-6)
    printf '    admin unix//run/caddy/admin.sock\n'
    if [[ -n "${ACME_EMAIL:-}" ]]; then
      printf '    email %s\n' "${ACME_EMAIL}"
    fi
    printf '}\n\n'

    if [[ -n "${SCANNER_DOMAIN:-}" ]]; then
      printf '%s {\n' "${SCANNER_DOMAIN}"
      printf '    reverse_proxy localhost:3000\n'
      printf '    header {\n'
      printf '        Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"\n'
      printf '        X-Content-Type-Options "nosniff"\n'
      printf '        X-Frame-Options "DENY"\n'
      printf '        Referrer-Policy "strict-origin-when-cross-origin"\n'
      # OWASP 2026: disable the legacy XSS auditor -- setting to 1 can itself
      # introduce XSS vulnerabilities in old browsers. Modern browsers ignore it.
      printf '        X-XSS-Protection "0"\n'
      # CSP for the block explorer SSR app (React Router v7 / Vite 8).
      # unsafe-inline in script-src is required for React Router's hydration
      # inline script (window.__DCC_CONFIG__) -- no nonce provider at Caddy layer.
      # frame-ancestors 'none' supersedes X-Frame-Options for CSP-aware browsers.
      printf '        Content-Security-Policy "default-src '\''self'\''; script-src '\''self'\'' '\''unsafe-inline'\''; style-src '\''self'\'' '\''unsafe-inline'\''; img-src '\''self'\'' data: blob: https:; font-src '\''self'\'' data:; connect-src '\''self'\'' https://*.decentralchain.io wss://*.decentralchain.io; worker-src '\''self'\'' blob:; frame-ancestors '\''none'\''; base-uri '\''self'\''; form-action '\''self'\''; object-src '\''none'\''"\n'
      # Disable all browser APIs the block explorer does not need.
      printf '        Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()"\n'
      # COOP: prevent Spectre cross-origin leaks by isolating the browsing context.
      printf '        Cross-Origin-Opener-Policy "same-origin"\n'
      printf '        -Server\n'
      printf '    }\n'
      printf '    encode gzip zstd\n'
      printf '    log\n'
      printf '}\n\n'
    fi

    if [[ -n "${DATA_SERVICE_DOMAIN:-}" ]]; then
      printf '%s {\n' "${DATA_SERVICE_DOMAIN}"
      printf '    reverse_proxy localhost:8080\n'
      printf '    header {\n'
      printf '        Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"\n'
      printf '        X-Content-Type-Options "nosniff"\n'
      printf '        Referrer-Policy "strict-origin-when-cross-origin"\n'
      printf '        -Server\n'
      printf '    }\n'
      printf '    encode gzip zstd\n'
      printf '    log\n'
      printf '}\n\n'
    fi

    if [[ -n "${WEBSOCKET_DOMAIN:-}" ]]; then
      printf '%s {\n' "${WEBSOCKET_DOMAIN}"
      # reverse_proxy with websocket upgrade -- Caddy handles the Upgrade header
      # automatically when the upstream speaks WebSocket protocol.
      printf '    reverse_proxy localhost:8081\n'
      printf '    header {\n'
      printf '        Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"\n'
      printf '        X-Content-Type-Options "nosniff"\n'
      printf '        Referrer-Policy "strict-origin-when-cross-origin"\n'
      printf '        -Server\n'
      printf '    }\n'
      printf '    log\n'
      printf '}\n\n'
    fi

    if [[ -n "${NODE_DOMAIN:-}" ]]; then
      printf '%s {\n' "${NODE_DOMAIN}"
      # Node REST API also serves WebSocket on the same port -- Caddy upgrades automatically.
      printf '    reverse_proxy localhost:6869\n'
      printf '    header {\n'
      printf '        Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"\n'
      printf '        X-Content-Type-Options "nosniff"\n'
      printf '        Referrer-Policy "strict-origin-when-cross-origin"\n'
      printf '        Access-Control-Allow-Origin "*"\n'
      printf '        -Server\n'
      printf '    }\n'
      # No rate_limit here: this Caddyfile is a temporary bootstrap placeholder,
      # overwritten within minutes by update-caddy.yml once provision.yml injects
      # secrets (see the "Ready for SSH secrets push" marker below) -- that's the
      # long-lived, real config, and it's where rate limiting is actually
      # implemented (verified working: docker/caddy-ratelimit/Dockerfile, built
      # by build-caddy-ratelimit.yml). Not worth duplicating the same multi-zone
      # config here for a config that lives for one bootstrap cycle.
      printf '    log\n'
      printf '}\n\n'
    fi

    if [[ -n "${MATCHER_DOMAIN:-}" ]]; then
      printf '%s {\n' "${MATCHER_DOMAIN}"
      printf '    reverse_proxy localhost:6886\n'
      printf '    header {\n'
      printf '        Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"\n'
      printf '        X-Content-Type-Options "nosniff"\n'
      printf '        Referrer-Policy "strict-origin-when-cross-origin"\n'
      printf '        Access-Control-Allow-Origin "*"\n'
      printf '        -Server\n'
      printf '    }\n'
      # No rate_limit here -- see the NODE_DOMAIN block's comment above.
      printf '    log\n'
      printf '}\n'
    fi
  } > /opt/dcc/caddy/Caddyfile
  chmod 644 /opt/dcc/caddy/Caddyfile
  chown deploy:deploy /opt/dcc/caddy/Caddyfile
  echo "[bootstrap] Caddyfile written to /opt/dcc/caddy/Caddyfile"

  # -- Download caddy.yml and start Caddy ------------------------------------
  # infra repo is public -- no auth needed. This runs at bootstrap time so
  # Caddy is available before the first application deploy.
  curl -fsSL \
    "https://raw.githubusercontent.com/Decentral-America/infra/main/compose/caddy.yml" \
    -o /opt/dcc/compose/caddy.yml
  chown deploy:deploy /opt/dcc/compose/caddy.yml

  NETWORK="${NETWORK}" docker compose -f /opt/dcc/compose/caddy.yml up -d
  echo "[bootstrap] Caddy TLS reverse proxy started"
fi

echo "[bootstrap] Bootstrap complete. Network: $NETWORK, Chain ID: $CHAIN_ID"

# Signal to provision.yml SSH push step that bootstrap is done and the server
# is ready to receive sensitive secrets (PGPASSWORD, wallet seed, matcher creds).
touch /opt/dcc/.bootstrap-complete
chmod 644 /opt/dcc/.bootstrap-complete
echo "[bootstrap] Ready for SSH secrets push. Waiting for provision.yml to inject sensitive values."
