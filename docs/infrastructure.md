# Infrastructure

This repo owns the cluster. Apps (e.g. servers-web) only deploy into their own namespace and report to it.

Each piece is one `infrastructure/<piece>/` folder, installed by its `install.sh` through the root `make <piece>`.
Host values for all of them live in the gitignored `infrastructure/site.env` (see `site.env.example`).

| Piece | Folder | Install |
|---|---|---|
| k3s, Traefik config, registry mirror, clock drop-in | `k3s/` | `make k3s` |
| Host firewall (ufw): SSH, LAN and pods in; game ports and 80/443 routed | `firewall/` | `make firewall` |
| Image registry, localhost:30500 only | `registry/` | `make registry` |
| Prometheus, Loki, Alloy, Grafana, kube-state-metrics | `monitoring/` | `make monitoring` |
| CrowdSec, bans scanners at Traefik ([crowdsec.md](crowdsec.md)) | `crowdsec/` | `make crowdsec` |
| Stuck-pod cleanup CronJob (every 5 min) | `maintenance/` | `make maintenance` |
| Off-host backups, rclone ([offsite-backups.md](offsite-backups.md)) | `offsite-backup/` | `make setup-offsite-backup` |
| n8n workflow automation, LAN-only ([n8n.md](n8n.md)) | `n8n/` | `make n8n`, `make n8n-workflows` |
| Vertical Pod Autoscaler, optional | `vpa/` | `infrastructure/vpa/install.sh` |

## k3s

`infrastructure/k3s/install.sh` writes
[`/etc/rancher/k3s/config.yaml`](https://docs.k3s.io/installation/configuration#configuration-file):
`node-name` (default: short hostname), `write-kubeconfig-mode: "600"` and `service-node-port-range=2456-32767`.
Re-running the installer rewrites flags, not this file. `kubectl` uses `~/.kube/config`.

`/etc/sysctl.d/90-inotify-limits.conf` raises the kernel's inotify instances: pods that watch
files share the default 128, and the pod that asks once they are gone exits on startup.

**Don't rename the node.** `local-path` PVs pin the node name, and that
field is immutable ([k3s storage](https://docs.k3s.io/storage)).

Traefik runs with `externalTrafficPolicy: Local`
([HelmChartConfig](https://docs.k3s.io/add-ons/helm#customizing-packaged-components-with-helmchartconfig)),
so middlewares see real client IPs, and logs every request for CrowdSec.

**After a reboot**, containerd can leave pods in `CreateContainerError`
("failed to reserve container name") that kubelet retries never clear.
`infrastructure/maintenance/` deletes such pods if a controller owns them, which recreates them.

## Monitoring

- **Host values** (Grafana/Loki/Prometheus hostnames, LAN CIDR) go in `infrastructure/site.env`.
- **Access:** Grafana, Prometheus and Loki's push path are LAN-only, via the
  `monitoring-lan-only@kubernetescrd` Traefik middleware.
- **Admin password:** `make grafana-password`.
- **Alerts:** `infrastructure/monitoring/config/alerting.yaml` posts to Discord (`ALERTS_DISCORD_WEBHOOK_URL`): disk,
  crash loops, silent games, certificates, off-host backups. Each links to Grafana, never a command.
- **Logs:** Alloy ships every pod's stdout/stderr to Loki (31 days), any `Password[...]` value redacted. Loki has no auth.
- **Datasources:** Loki (uid `loki`) and Prometheus (uid `ffyierrb4yl8gd`).
- **Object state:** kube-state-metrics answers what kubelet and cadvisor can't —
  pods that never scheduled, failed Jobs, PVC sizes, node conditions. Its `--resources`
  flag lists what it collects; widening it needs the matching verbs in its ClusterRole.
  A finished Job reads `phase="Succeeded"`, so filter on `Pending|Failed|Unknown`.

## Reporting from an app

An app never edits Grafana, Loki or their ingresses. It only:

1. **Logs** to stdout (JSON lines parse with `| json`).
2. **Ships dashboards** as a ConfigMap in its own namespace, labeled
   `grafana_dashboard: "1"`, with the annotation `grafana_folder: <folder>`.
   The [k8s-sidecar](https://github.com/kiwigrid/k8s-sidecar) loads them.
   Grafana UI edits aren't saved; export the JSON to the repo instead.
3. **Pushes images** to `localhost:30500/<app>/<image>`.

Machines outside the cluster push logs to `http://$LOKI_HOST/loki/api/v1/push`
(e.g. [Alloy](https://grafana.com/docs/alloy/latest/reference/components/loki/loki.write/)).
