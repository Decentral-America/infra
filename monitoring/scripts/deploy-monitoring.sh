#!/usr/bin/env bash
set -e

# 2 GiB of extra swap on the 8 GB testnet host (runbooks/vps-maintenance.md, ECO-2503). Idempotent;
# bootstrap.sh does the same for a new host.
if ! sudo swapon --show=NAME --noheadings | grep -qx /swapfile; then
  if [ ! -f /swapfile ]; then
    sudo fallocate -l 2G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
  fi
  sudo swapon /swapfile
fi
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
sudo swapon --show

sudo cp /tmp/prometheus.yml /opt/dcc/monitoring/prometheus.yml
sudo cp /tmp/alerts.yml /opt/dcc/monitoring/alerts.yml
sudo cp /tmp/loki-config.yaml /opt/dcc/monitoring/loki-config.yaml
sudo cp /tmp/config.alloy /opt/dcc/monitoring/config.alloy
sudo cp /tmp/alertmanager.yml /opt/dcc/monitoring/alertmanager.yml
sudo cp /tmp/alert-webhook.py /opt/dcc/monitoring/alert-webhook.py
sudo cp /tmp/exporter.py /opt/dcc/monitoring/exporter.py
sudo cp /tmp/blackbox.yml /opt/dcc/monitoring/blackbox.yml
# Prometheus file_sd target for the LKE chain metrics-exporter NodePort (job
# lke-chain). Written by deploy-monitoring-stack.yml from the LKE worker's current
# public IP. Installed via a temp file + mv so Prometheus never reads a partial
# file. If this deploy did not ship one and none exists yet, install an empty
# list: Prometheus then has no lke-chain target and LkeGeneratorsDown fires.
sudo mkdir -p /opt/dcc/monitoring/file_sd
if [ -f /tmp/lke-chain.json ]; then
  sudo install -m 644 /tmp/lke-chain.json /opt/dcc/monitoring/file_sd/.lke-chain.json.tmp
  sudo mv -f /opt/dcc/monitoring/file_sd/.lke-chain.json.tmp /opt/dcc/monitoring/file_sd/lke-chain.json
elif [ ! -f /opt/dcc/monitoring/file_sd/lke-chain.json ]; then
  echo '[]' | sudo tee /opt/dcc/monitoring/file_sd/lke-chain.json >/dev/null
fi
echo "lke-chain file_sd targets: $(cat /opt/dcc/monitoring/file_sd/lke-chain.json)"
sudo mkdir -p /opt/dcc/monitoring/datasources
sudo cp /tmp/loki.yaml /opt/dcc/monitoring/datasources/loki.yaml
sudo cp /tmp/prometheus.yaml /opt/dcc/monitoring/datasources/prometheus.yaml
sudo mkdir -p /opt/dcc/compose
sudo cp /tmp/loki-compose.yml /opt/dcc/compose/loki.yml
sudo cp /tmp/prometheus-compose.yml /opt/dcc/compose/prometheus.yml
# Grafana config + compose (optional — only if this deploy shipped them).
if [ -f /tmp/grafana.ini ]; then
  sudo cp /tmp/grafana.ini /opt/dcc/monitoring/grafana.ini
  sudo mkdir -p /opt/dcc/monitoring/dashboards
  sudo cp /tmp/dashboards.yaml /opt/dcc/monitoring/dashboards/dashboards.yaml
  sudo cp /tmp/testnet.json /opt/dcc/monitoring/dashboards/testnet.json
  sudo cp /tmp/grafana-compose.yml /opt/dcc/compose/grafana.yml
fi
# Container restart/OOM metrics for ContainerRestartLoop: a root systemd timer writes them each
# minute into node-exporter's textfile directory (read through its /host mount).
if [ -f /tmp/docker-state-textfile.sh ]; then
  sudo install -d -m 0755 /opt/dcc/scripts /var/lib/node_exporter/textfile
  sudo install -m 0755 -o root -g root /tmp/docker-state-textfile.sh /opt/dcc/scripts/docker-state-textfile.sh
  sudo install -m 0644 -o root -g root /tmp/dcc-docker-state.service /etc/systemd/system/dcc-docker-state.service
  sudo install -m 0644 -o root -g root /tmp/dcc-docker-state.timer /etc/systemd/system/dcc-docker-state.timer
  sudo systemctl daemon-reload
  sudo systemctl enable --now dcc-docker-state.timer
  sudo systemctl start dcc-docker-state.service
  rm -f /tmp/docker-state-textfile.sh /tmp/dcc-docker-state.service /tmp/dcc-docker-state.timer
fi
# Websocket end-to-end canary (ECO-2103). Installed BEFORE the Prometheus reload below, so the new
# WebsocketUpdateCanaryFailing rule does not fire on a missing metric. The topic is not a secret; an
# existing /etc/dcc/ws-canary.env is kept so it can be changed on the host.
if [ -f /tmp/ws-update-canary.py ]; then
  sudo install -d -m 0755 /opt/dcc/scripts /etc/dcc /var/lib/node_exporter/textfile
  sudo install -m 0755 -o root -g root /tmp/ws-update-canary.py /opt/dcc/scripts/ws-update-canary.py
  sudo install -m 0644 -o root -g root /tmp/dcc-ws-canary.service /etc/systemd/system/dcc-ws-canary.service
  sudo install -m 0644 -o root -g root /tmp/dcc-ws-canary.timer /etc/systemd/system/dcc-ws-canary.timer
  if [ ! -f /etc/dcc/ws-canary.env ]; then
    echo 'WS_CANARY_TOPIC=topic://state/31LAqgqVTLySNCPuYqgLAYhcgS76wvBaLr9/ws_heartbeat' | sudo tee /etc/dcc/ws-canary.env >/dev/null
    echo 'WS_CANARY_TIMEOUT=1000' | sudo tee -a /etc/dcc/ws-canary.env >/dev/null
  fi
  sudo systemctl daemon-reload
  sudo systemctl enable --now dcc-ws-canary.timer
  sudo systemctl start --no-block dcc-ws-canary.service
  rm -f /tmp/ws-update-canary.py /tmp/dcc-ws-canary.service /tmp/dcc-ws-canary.timer
fi

# Redis + redis-exporter from compose/redis.yml (ECO-2103: noeviction; exporter version in compose/redis.yml). `up -d` recreates
# only a container whose definition changed; the data volume (AOF) is kept. Never --remove-orphans or -v.
if [ -f /tmp/redis-compose.yml ]; then
  echo "=== Redis + redis-exporter ==="
  sudo cp /tmp/redis-compose.yml /opt/dcc/compose/redis.yml
  REDIS_PASS=$(sudo grep '^REDIS_PASSWORD=' /opt/dcc/secrets/testnet.env | cut -d= -f2-)
  [ -n "$REDIS_PASS" ] || { echo "ERROR: REDIS_PASSWORD missing in /opt/dcc/secrets/testnet.env"; exit 1; }
  NETWORK=testnet REDIS_PASSWORD="$REDIS_PASS" docker compose -p redis-testnet -f /opt/dcc/compose/redis.yml up -d --wait --wait-timeout 90
  unset REDIS_PASS
  rm -f /tmp/redis-compose.yml
fi
rm -f /tmp/prometheus.yml /tmp/alerts.yml /tmp/loki-config.yaml \
      /tmp/config.alloy /tmp/alertmanager.yml /tmp/alert-webhook.py \
      /tmp/loki.yaml /tmp/prometheus.yaml /tmp/loki-compose.yml /tmp/prometheus-compose.yml \
      /tmp/grafana.ini /tmp/grafana-compose.yml /tmp/dashboards.yaml /tmp/testnet.json \
      /tmp/lke-chain.json /tmp/blackbox.yml

# Every compose file in /opt/dcc/compose otherwise shares the same default
# Compose project name (the directory basename), so --remove-orphans on one
# service's file treats every OTHER service's containers as orphans and
# deletes them (this took down loki/alertmanager/alert-webhook/promtail
# during the 2026-07-04 redis redeploy incident). Pin isolated project names.
PROMETHEUS_PROJECT="prometheus-testnet"
LOKI_PROJECT="loki-testnet"

# One-time migration: containers created before -p was added to this script
# carry the old directory-based project label ("compose"), which conflicts
# on container name with the newly-project-scoped `up` below (it doesn't
# recognize them as belonging to $PROMETHEUS_PROJECT/$LOKI_PROJECT and tries
# to create a same-named container from scratch). Remove only if the
# existing container's project label doesn't already match the target.
# (promtail-testnet is intentionally absent here: it already carries the
# correct loki-testnet project label from the prior deploy, so
# --remove-orphans below will correctly remove it as a decommissioned
# service now that the alloy migration has replaced it in loki.yml.)
for c in prometheus-testnet:$PROMETHEUS_PROJECT alertmanager-testnet:$PROMETHEUS_PROJECT alert-webhook-testnet:$PROMETHEUS_PROJECT loki-testnet:$LOKI_PROJECT; do
  name="${c%%:*}"; want="${c##*:}"
  have=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$name" 2>/dev/null || true)
  if [ -n "$have" ] && [ "$have" != "$want" ]; then
    echo "Removing $name (project '$have' != '$want')..."
    docker rm -f "$name"
  fi
done

echo "=== Restart Prometheus (picks up volume mounts + new config) ==="
NETWORK=testnet docker compose -p "$PROMETHEUS_PROJECT" -f /opt/dcc/compose/prometheus.yml up -d --remove-orphans prometheus
# `up -d` does not restart a running Prometheus when only its bind-mounted prometheus.yml/alerts.yml
# changed (2026-10-10: a new rule deployed but 14 of 15 rules loaded). Reload in place (lifecycle API is
# enabled) so rule/config changes always apply without losing the TSDB head.
for _ in $(seq 1 30); do curl -sf -o /dev/null http://127.0.0.1:9091/-/ready && break; sleep 2; done
if curl -sf -XPOST http://127.0.0.1:9091/-/reload; then
  echo "Prometheus config reloaded"
else
  echo "ERROR: Prometheus reload failed"
  exit 1
fi

echo "=== Recreate exporter (mounts exporter.py; force-recreate to reload the new file) ==="
NETWORK=testnet docker compose -p "$PROMETHEUS_PROJECT" -f /opt/dcc/compose/prometheus.yml up -d --force-recreate exporter
sleep 4
curl -s http://127.0.0.1:9101/metrics 2>/dev/null | grep -c "dcc_service_up" | sed 's/^/  dcc_service_up series: /' || echo "  (exporter not reachable)"
sleep 5
curl -s http://127.0.0.1:9091/api/v1/rules 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
groups=d.get('data',{}).get('groups',[])
print('Rule groups:',len(groups))
for g in groups: print(' ',g.get('name'),':',len(g.get('rules',[])))
" || echo "(prometheus not reachable)"

echo "=== Start host + Postgres exporters (feed HostDiskSpaceLow / PostgresDatabaseGrowthHigh) ==="
NETWORK=testnet docker compose -p "$PROMETHEUS_PROJECT" -f /opt/dcc/compose/prometheus.yml up -d node-exporter postgres-exporter
sleep 4
curl -s http://127.0.0.1:9100/metrics 2>/dev/null | grep -c '^node_filesystem_avail_bytes' | sed 's/^/  node_filesystem_avail_bytes series: /' || echo "  (node-exporter not reachable)"
curl -s http://127.0.0.1:9187/metrics 2>/dev/null | grep -E '^pg_up ' || echo "  (postgres-exporter not reachable)"

echo "=== (Re)start blackbox exporter (endpoint probes; blackbox.yml is read at startup) ==="
NETWORK=testnet docker compose -p "$PROMETHEUS_PROJECT" -f /opt/dcc/compose/prometheus.yml up -d --force-recreate blackbox-exporter
for _ in $(seq 1 15); do curl -sf -o /dev/null http://127.0.0.1:9115/-/healthy && break; sleep 2; done
if curl -sf -o /dev/null http://127.0.0.1:9115/-/healthy; then echo "  blackbox-exporter healthy"; else echo "ERROR: blackbox-exporter not healthy"; exit 1; fi

echo "=== (Re)start Loki + Alloy (removes decommissioned promtail-testnet) ==="
# --force-recreate: loki-config.yaml and config.alloy are bind-mounted files, which both programs read only
# at startup; plain `up -d` leaves running containers on the old config (a Loki config fix deployed
# 2026-10-07 silently did not apply until a manual restart). Alloy buffers and retries during the restart.
NETWORK=testnet docker compose -p "$LOKI_PROJECT" -f /opt/dcc/compose/loki.yml up -d --remove-orphans --force-recreate
docker ps | grep -E "loki|alloy" || echo "(not running)"
sleep 5
curl -s http://127.0.0.1:3100/ready 2>/dev/null || echo "(loki not ready)"

echo "=== Restart Alertmanager + Alert Webhook ==="
# --force-recreate: alertmanager.yml and alert-webhook.py are bind-mounted files read only at startup;
# plain `up -d` left both on the old version (2026-10-10: Alertmanager kept the broken bearer_token_file
# for 5 days after the fix was deployed, until a manual /-/reload).
# The alertmanager entrypoint exits 1 without /opt/dcc/secrets/alertmanager-testnet.env (SMTP keys, written by
# push-secrets via render-service-env.sh): run push-secrets first on a host that predates the email receiver.
[ -f /opt/dcc/secrets/alertmanager-testnet.env ] || { echo "ERROR: /opt/dcc/secrets/alertmanager-testnet.env missing; run push-secrets.yml first"; exit 1; }
NETWORK=testnet docker compose -p "$PROMETHEUS_PROJECT" -f /opt/dcc/compose/prometheus.yml up -d --force-recreate alertmanager alert-webhook
for _ in $(seq 1 30); do curl -sf -o /dev/null http://127.0.0.1:9093/-/ready && break; sleep 2; done
if curl -sf -o /dev/null http://127.0.0.1:9093/-/ready; then echo "  alertmanager ready"
else echo "ERROR: alertmanager not ready: $(docker logs --tail 20 alertmanager-testnet 2>&1)"; exit 1; fi

# Grafana — isolated compose project so --remove-orphans elsewhere can't touch it, and so it
# doesn't treat the other monitoring containers as orphans (see the 2026-07-04 incident note above).
# NO --remove-orphans here. Only runs if this deploy shipped the grafana files.
if [ -f /opt/dcc/compose/grafana.yml ]; then
  echo "=== (Re)start Grafana ==="
  GRAFANA_PROJECT="grafana-testnet"
  have=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' grafana-testnet 2>/dev/null || true)
  if [ -n "$have" ] && [ "$have" != "$GRAFANA_PROJECT" ]; then
    echo "Removing grafana-testnet (project '$have' != '$GRAFANA_PROJECT')..."
    docker rm -f grafana-testnet
  fi
  # --force-recreate so a changed mounted grafana.ini (e.g. auth lockdown) is actually
  # reloaded — grafana reads its config only at startup, and plain `up -d` won't restart
  # a running container when only a bind-mounted file's contents changed.
  # Public (shared) dashboard for the admin embed (anonymous access is off). The Grafana API needs
  # basic auth, which the real instance disables, so a throwaway instance on the same data volume
  # (basic auth on, port 3003) creates it while the real one is stopped. Idempotent; the token is a
  # public constant that must equal the one in compose/admin-dashboard.yml.
  PUBLIC_DASHBOARD_TOKEN="1255a802508eddc1e9e74080cf7b68c8"
  BOOT_FAIL=0
  PW=$(sudo grep '^GF_SECURITY_ADMIN_PASSWORD=' /opt/dcc/secrets/grafana-testnet.env | cut -d= -f2-)
  gcurl() { printf 'user = "admin:%s"\n' "$PW" | curl -sS -m 20 -K - "$@"; }
  BOOT_API=http://127.0.0.1:3003/api
  docker stop grafana-testnet >/dev/null 2>&1 || true
  docker rm -f grafana-bootstrap >/dev/null 2>&1 || true
  # GF_SECURITY_ADMIN_PASSWORD only applies when Grafana first creates the admin user, so the volume's
  # password can differ from the env file (observed 2026-10-25: 401). Sync it; stdin keeps it off argv.
  printf '%s' "$PW" | NETWORK=testnet docker compose -p "$GRAFANA_PROJECT" -f /opt/dcc/compose/grafana.yml run --rm -T --no-deps \
    --entrypoint grafana grafana cli admin reset-admin-password --password-from-stdin >/dev/null 2>&1 || echo "WARN: admin password sync failed"
  if NETWORK=testnet docker compose -p "$GRAFANA_PROJECT" -f /opt/dcc/compose/grafana.yml run -d --no-deps --name grafana-bootstrap \
       -e GF_AUTH_BASIC_ENABLED=true -e GF_SERVER_HTTP_PORT=3003 grafana >/dev/null; then
    ok=0
    # /api/health answers before dashboard provisioning has finished, so wait for the provisioned dashboard itself.
    for _ in $(seq 1 45); do [ "$(gcurl -o /dev/null -w '%{http_code}' ${BOOT_API}/dashboards/uid/testnet || true)" = 200 ] && { ok=1; break; }; sleep 2; done
    if [ "$ok" = 1 ]; then
      cur=$(gcurl ${BOOT_API}/dashboards/uid/testnet/public-dashboards || true)
      if echo "$cur" | grep -q "$PUBLIC_DASHBOARD_TOKEN"; then
        echo "  public dashboard already present"
      else
        old_uid=$(echo "$cur" | grep -o '"uid":"[^"]*"' | head -1 | cut -d'"' -f4 || true)
        [ -z "$old_uid" ] || gcurl -X DELETE "${BOOT_API}/dashboards/uid/testnet/public-dashboards/${old_uid}" >/dev/null || true
        gcurl -X POST -H 'Content-Type: application/json' ${BOOT_API}/dashboards/uid/testnet/public-dashboards \
          -d "{\"isEnabled\":true,\"share\":\"public\",\"accessToken\":\"${PUBLIC_DASHBOARD_TOKEN}\",\"timeSelectionEnabled\":false,\"annotationsEnabled\":false}" \
          > /tmp/pubdash.out 2>&1 || true
        if grep -q "$PUBLIC_DASHBOARD_TOKEN" /tmp/pubdash.out; then echo "  public dashboard created"
        else echo "ERROR: public dashboard creation failed: $(head -c 300 /tmp/pubdash.out)"; BOOT_FAIL=1; fi
      fi
    else
      echo "ERROR: bootstrap grafana never served the provisioned dashboard (or admin auth failed): $(gcurl ${BOOT_API}/dashboards/uid/testnet 2>&1 | head -c 200)"; BOOT_FAIL=1
    fi
  else
    echo "ERROR: could not start bootstrap grafana"; BOOT_FAIL=1
  fi
  unset PW
  docker rm -f grafana-bootstrap >/dev/null 2>&1 || true
  NETWORK=testnet docker compose -p "$GRAFANA_PROJECT" -f /opt/dcc/compose/grafana.yml up -d --force-recreate
  sleep 5
  curl -s http://127.0.0.1:3002/api/health 2>/dev/null && echo "  (grafana healthy)" || echo "  (grafana not ready yet — check logs)"
  # Anonymous access must now be refused and the public dashboard must serve without login.
  [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3002/api/org)" = 401 ] || { echo "ERROR: grafana still allows anonymous /api/org"; BOOT_FAIL=1; }
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3002/api/public/dashboards/$PUBLIC_DASHBOARD_TOKEN")" = 200 ] || { echo "ERROR: public dashboard not served"; BOOT_FAIL=1; }
  [ "$BOOT_FAIL" = 0 ] || exit 1
fi
