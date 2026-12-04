#!/usr/bin/env bash
# CrowdSec in the crowdsec namespace, plus the Traefik bouncer middleware. Run before Traefik
# loads infrastructure/k3s/traefik-config.yaml, which references the middleware. Safe to re-run.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}" # /etc/rancher/k3s/k3s.yaml is root-only
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

CHART_VERSION=0.24.3

kubectl create namespace crowdsec --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl -n crowdsec get secret bouncer-key >/dev/null 2>&1; then
  kubectl -n crowdsec create secret generic bouncer-key --from-literal=key="$(openssl rand -hex 32)"
fi

helm repo add crowdsec https://crowdsecurity.github.io/helm-charts >/dev/null
helm repo update crowdsec >/dev/null
helm upgrade --install crowdsec crowdsec/crowdsec --version "$CHART_VERSION" \
  -n crowdsec -f infrastructure/crowdsec/values.yaml --wait --timeout 10m

# The chart's agent registers unconditionally under its pod name, so a reboot that clears
# its credentials volume leaves that name taken on the LAPI and the agent never starts again.
kubectl -n crowdsec patch daemonset crowdsec-agent --type=strategic -p "$(cat <<'PATCH'
spec:
  template:
    spec:
      initContainers:
        - name: wait-for-lapi-and-register
          command:
            - sh
            - -c
            - |
              set -e
              until nc "$LAPI_HOST" "$LAPI_PORT" -z; do echo waiting for lapi to start; sleep 5; done
              ln -sfn /staging/etc/crowdsec /etc/crowdsec
              if [ ! -s /tmp_config/local_api_credentials.yaml ]; then
                cscli lapi register --machine "$USERNAME-$(cut -c1-8 /proc/sys/kernel/random/boot_id)" \
                  -u "$LAPI_URL" --token "$REGISTRATION_TOKEN"
                cp /etc/crowdsec/local_api_credentials.yaml /tmp_config/local_api_credentials.yaml
              fi
PATCH
)"

# One machine per boot stays registered; the ones whose agent is gone only clutter the list.
kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli machines prune --duration 24h --force

kubectl apply -f infrastructure/crowdsec/bouncer-middleware.yaml

# Beside the website's own dashboards, in Grafana's Website folder.
kubectl -n crowdsec create configmap crowdsec-dashboards --from-file=infrastructure/crowdsec/grafana/dashboards/ \
  --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_dashboard=1 -o yaml \
  | kubectl annotate --local -f - grafana_folder=Website -o yaml \
  | kubectl apply --server-side -f -
