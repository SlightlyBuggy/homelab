# homelab

k3s home cluster running on-prem. Traefik (built into k3s) handles ingress, MetalLB provides a stable internal LoadBalancer IP, and Cloudflare handles external DNS with a dynamic-IP updater.

---

## Architecture

```
Internet → Cloudflare DNS → home router → 192.168.0.128 (MetalLB/Traefik) ← LAN only (/etc/hosts)
                                              │                                    │
                              ┌───────────────┴───────┐                            │
                              │                       │                            │
              hunterandmarykate.org/hunter   hunterandmarykate.org/grafana   rain-barrel.hunterandmarykate.org
                     (portfolio)                   (Grafana)                   (rain barrel app)
```

| Component | Role |
|---|---|
| k3s | Kubernetes distribution (includes Traefik + local-path provisioner). 3 server nodes, embedded etcd |
| kube-vip | Floating IP `192.168.0.131` for the Kubernetes API, so kubeconfigs don't depend on one node |
| MetalLB | Assigns `192.168.0.128` to the Traefik LoadBalancer Service |
| Traefik | Ingress controller — routes by host + path |
| kube-prometheus-stack | Prometheus + Grafana + Alertmanager + exporters |
| loki-stack | Loki + Promtail — log aggregation, queryable in Grafana |
| cloudflare-ddns | CronJob that keeps the Cloudflare A record pointing at the home IP |

---

## Router setup (one-time, manual)

### 1. Reserve the MetalLB IP

`192.168.0.128` is the static IP MetalLB assigns to the Traefik LoadBalancer. Make sure your router's DHCP range **does not include** `192.168.0.128` — either shrink the pool or add a static reservation. If the router hands out `.128` to a device, Traefik becomes unreachable.

The full MetalLB address pool is `192.168.0.128/26` (`.128`–`.191`). The entire range should be outside DHCP.

Static IPs in use:

| IP | Used by |
|---|---|
| `192.168.0.128` | Traefik (MetalLB) |
| `192.168.0.129` | `rba-db-service` (MetalLB) |
| `192.168.0.130` | `mqtt-service` (MetalLB) |
| `192.168.0.131` | Kubernetes API floating IP (kube-vip — not MetalLB; `autoAssign: false` keeps MetalLB off it) |

> **Known issue:** `k3s1` (`.169`) and `k3s2` (`.171`) currently get DHCP leases *inside* the pool range, so the router's DHCP range does overlap it. Nothing collides today because MetalLB only hands out explicitly requested IPs, but the router's DHCP range should be shrunk (or the nodes given reservations) to match the rule above.

### 2. Port forward to the MetalLB IP

Forward **both** ports to `192.168.0.128`:

| External port | Internal port | Protocol |
|---|---|---|
| 80 | 80 | TCP |
| 443 | 443 | TCP |

---

## Nodes (one-time, manual)

| Node | IP | Interface | OS |
|---|---|---|---|
| k3s1 | 192.168.0.169 | `wlp1s0` (Wi-Fi) | Debian 12 |
| k3s2 | 192.168.0.171 | `wlo2` (Wi-Fi) | Debian 12 |
| k3s3 | 192.168.0.240 | `wlo2` (Wi-Fi) | Debian 13 |

All three are k3s **servers** (control plane + etcd). Every node has an unplugged `eno1`; wiring them is the single biggest reliability improvement left — Wi-Fi drops remove the default route and k3s crash-loops (`no default routes found`) until it's back.

### k3s config

Each node's `/etc/rancher/k3s/config.yaml` must contain (in addition to its existing `disable: [servicelb]` / `server:` lines):

```yaml
tls-san:
  - 192.168.0.131                                # kube-vip floating API IP
kube-apiserver-arg:
  - default-not-ready-toleration-seconds=60      # evict pods from a dead node after 60s, not 300s
  - default-unreachable-toleration-seconds=60
```

Apply with `sudo systemctl restart k3s`, **one node at a time**, waiting for `Ready` between nodes. Pods keep running across a k3s restart. The toleration defaults only apply to pods created afterwards — `kubectl rollout restart` deployments to pick them up.

Also on every node:

- Wi-Fi power save off: `/etc/NetworkManager/conf.d/wifi-powersave-off.conf` with `[connection]` / `wifi.powersave = 2`
- `hunter` in the `systemd-journal` group (read-only log access for debugging)

### Firewall (k3s3 only)

k3s3 runs UFW (the others have no firewall). It must allow the LAN and the k3s pod/service networks, or the API (6443), MetalLB memberlist (7946) and node-exporter (9100) are unreachable from other nodes:

```bash
sudo ufw allow from 192.168.0.0/16 comment 'LAN + cluster nodes'
sudo ufw allow from 10.42.0.0/16 comment 'k3s pod network'
sudo ufw allow from 10.43.0.0/16 comment 'k3s service network'
```

### kubeconfig

Point clients at the floating IP, not a node:

```bash
kubectl config set-cluster default --server=https://192.168.0.131:6443
```

---

## High availability

Losing any one node is survivable without intervention. Measured by unplugging the busiest node (DB primary, active CNPG operator, kube-vip leader):

| What | Recovery |
|---|---|
| Kubernetes API via `192.168.0.131` | ~20s (kube-vip moves the IP) |
| CNPG operator | ~20s (standby takes the leader lease) |
| Postgres primary | ~90s (promoted ~15s after the node is marked `NotReady`) |
| Portfolio (`/hunter`) | Intermittent errors for ~75s, never fully down (2 replicas) |
| Rain barrel | ~2.5 min (single Django replica waits for detection + 60s eviction) |
| Grafana / Alertmanager / Prometheus / Loki | Down until their node returns — `local-path` volumes are pinned to one node |

Most of what's left is node-failure detection (~40–75s before `NotReady`). Lowering kube-controller-manager's `node-monitor-grace-period` would shrink it, but don't do that while the nodes are on Wi-Fi.

### What keeps it HA

| Piece | Where it's configured |
|---|---|
| etcd quorum (3 members) | k3s; check with `kubectl get --raw '/readyz?verbose' \| grep etcd` |
| API floating IP | `manifests/kube-vip.yaml` + `tls-san` on each node |
| Traefik 2 replicas, anti-affinity, PDB | `manifests/traefik-config.yaml` |
| Portfolio 2 replicas, spread across nodes | `values/hunter-portfolio.yaml` + chart `topologySpreadConstraints` |
| Postgres instances on separate nodes | `podAntiAffinityType: required` in the rain-barrel chart |
| 60s pod eviction | `kube-apiserver-arg` on each node (above) |
| **CNPG operator 2 replicas, spread** | **`kubectl` only — not in any repo** (see below) |
| **CoreDNS 2 replicas** | **`kubectl` only — not in any repo** (see below) |

### Settings applied with kubectl (not in this repo)

These live only in the cluster. Re-apply them after reinstalling CNPG or rebuilding the cluster:

```bash
# CNPG operator (installed from the upstream manifest, not helm). Already runs --leader-elect.
kubectl -n cnpg-system patch deploy cnpg-controller-manager --type=merge -p '{"spec":{"replicas":2,"template":{"spec":{"topologySpreadConstraints":[{"maxSkew":1,"topologyKey":"kubernetes.io/hostname","whenUnsatisfiable":"DoNotSchedule","labelSelector":{"matchLabels":{"app.kubernetes.io/name":"cloudnative-pg"}}}]}}}}'

# CoreDNS (k3s-managed manifest has no replicas field, so this survives k3s restarts;
# it already spreads across nodes)
kubectl -n kube-system scale deploy coredns --replicas=2
```

---

## Cloudflare DDNS (one-time, manual)

The `cloudflare-ddns` Helm chart lives in the `personalSite` repo at `helm/cloudflare-ddns/`. It runs a CronJob every 5 minutes that fetches the home IP and updates the Cloudflare A record if it changed.

### Prerequisites
- **Zone ID**: Cloudflare dashboard → `hunterandmarykate.org` → Overview → bottom-right "Zone ID"
- **API Token**: Cloudflare dashboard → My Profile → API Tokens → Create Token → "Edit zone DNS" template, scoped to `hunterandmarykate.org`

### Deploy
```bash
helm install cloudflare-ddns ./helm/cloudflare-ddns \
  --set cloudflare.apiToken=<your-token> \
  --set cloudflare.zoneId=<your-zone-id>
```

### Verify
```bash
kubectl create job ddns-test --from=cronjob/cloudflare-ddns-cloudflare-ddns
kubectl logs -l job-name=ddns-test -f
```

---

## Deploying the stack

### 1. Apply manifests

The manifests directory contains resources that live outside of helmfile (MetalLB pool, Traefik config, Grafana BasicAuth middleware). Apply them first:

```bash
kubectl apply -f manifests/
```

> **Note:** `manifests/grafana-basicauth.yaml` only contains the Traefik Middleware definition. The Secret it references (`grafana-basicauth-secret`) must be created separately — see the Grafana BasicAuth section below.

### 2. Seed the prometheus-operator CRDs (first-time only)

`helmfile apply` runs a diff against the live cluster API before applying anything. On a fresh cluster the Prometheus Operator CRDs (`Alertmanager`, `Prometheus`, `ServiceMonitor`, etc.) don't exist yet, so the diff step fails. Seed them first:

```bash
helmfile -l name=prometheus-operator-crds sync
```

After this one-time step, regular `helmfile apply` works for all future deploys.

### 3. Deploy everything

```bash
helmfile apply
```

### Chart versions are pinned

Every remote chart in `helmfile.yaml` has a `version:`. Without it, `helmfile apply` silently pulls the latest chart — including major-version jumps. To upgrade, bump the pin deliberately and review `helmfile -l name=<release> diff` before applying.

---

## Traefik

Traefik is k3s's bundled chart, not a helmfile release. We only customize it through `HelmChartConfig` objects in `manifests/`:

| File | Purpose |
|---|---|
| `traefik-config.yaml` | Pinned LB IP, 2 replicas with required anti-affinity across nodes, PDB `minAvailable: 1` |
| `traefik-crd-config.yaml` | No real values — exists only to trigger CRD upgrades (see below) |

**Any change to a `HelmChartConfig` re-runs k3s's `helm-install-*` job against the chart version bundled with the running k3s**, not the version currently deployed. After a k3s upgrade, editing `traefik-config.yaml` for an unrelated reason (e.g. replicas) will also upgrade Traefik — possibly a major version. Check first:

```bash
helm -n kube-system history traefik | tail -1                          # deployed chart
kubectl -n kube-system get helmchart traefik -o jsonpath='{.spec.chart}'   # chart k3s will install
```

### Upgrading Traefik

The CRD chart must be upgraded before the controller, and k3s only re-runs its job when `traefik-crd`'s config changes:

1. Bump `crdRevision` in `manifests/traefik-crd-config.yaml` to the new chart version and `kubectl apply` it. Confirm with `helm -n kube-system history traefik-crd`.
2. Apply `manifests/traefik-config.yaml` (any change triggers the controller upgrade). Confirm with `helm -n kube-system history traefik` and `kubectl -n kube-system rollout status deploy/traefik`.
3. Check `/hunter/`, `/grafana/` (expect 401 BasicAuth) and rain-barrel.

With 2 replicas and the PDB, the rollout costs at most a request or two while the old pod drains.

---

## Monitoring storage

Grafana, Prometheus and Loki all use `local-path` volumes, which live on whichever node the pod first lands on (`/var/lib/rancher/k3s/storage/` there) and are pinned to it. They survive pod restarts and reschedules, but **not** losing that node or its disk.

`local-path` does not enforce the requested size, so retention settings are what actually bound disk use:

| Component | Volume | Retention |
|---|---|---|
| Prometheus | 20Gi | `retention: 15d`, `retentionSize: 15GB` |
| Loki | 10Gi | 30d via compactor (`retention_period: 720h`) |
| Grafana | 1Gi | n/a (SQLite DB: UI-made dashboards, users, password changes) |

### Changing Loki persistence settings

StatefulSet `volumeClaimTemplates` are immutable, so `helmfile apply` fails if `loki.persistence` changes. Delete the StatefulSet first (this deletes the pod; the PVC is kept unless you delete it too):

```bash
kubectl -n monitoring delete statefulset loki-stack
helmfile -l name=loki-stack apply
```

Prometheus doesn't need this — the operator recreates its StatefulSet itself.

---

## Grafana BasicAuth secret (manual, out of band)

The `grafana-basicauth-secret` Secret is **not managed in the manifests** — if it were, a `kubectl apply` would overwrite it with an empty/placeholder value and break the route. Create it once manually:

```bash
HASH=$(openssl passwd -apr1)   # prompts for password
kubectl --namespace monitoring create secret generic grafana-basicauth-secret \
  --from-literal="users=admin:$HASH"
```

### Changing the BasicAuth password
```bash
HASH=$(openssl passwd -apr1)
kubectl --namespace monitoring patch secret grafana-basicauth-secret \
  --type='json' \
  -p="[{\"op\":\"replace\",\"path\":\"/stringData\",\"value\":{\"users\":\"admin:$HASH\"}}]"
```

> **Why `removeHeader: true` on the middleware?**
> Traefik's BasicAuth middleware forwards the `Authorization: Basic` header to the upstream service unless told not to. Grafana sees that header and tries to authenticate the user against it — using the BasicAuth password, not the Grafana password. This causes the Grafana login form to silently fail with 401. `removeHeader: true` strips the header after Traefik validates it so Grafana never sees it.

---

## Grafana

URL: `http://hunterandmarykate.org/grafana`

Login is two-step:
1. **Browser BasicAuth popup** — credentials from `grafana-basicauth-secret` (see above)
2. **Grafana login form** — `admin` + the password from the Grafana secret

### Get the initial Grafana admin password
```bash
kubectl --namespace monitoring get secret kube-prometheus-stack-grafana \
  -o jsonpath="{.data.admin-password}" | base64 -d; echo
```

### Changing the Grafana admin password

**Use the Grafana UI only.** Do not use `grafana cli admin reset-admin-password` — Grafana 13 enforces unified storage for all resources, and the CLI writes to the legacy SQLite path. The CLI reports success but the change has no effect.

Password changes made through the UI are persisted in unified storage and survive pod restarts.

---

## Rain barrel app

URL: `http://rain-barrel.hunterandmarykate.org` (LAN only)

The ingress lives in the `rain-barrel-automation-helm` chart and routes by **host**, not path. There is intentionally no Cloudflare DNS record for the subdomain — the app has no auth and controls the sprinklers, so it stays off the internet. To reach it, add this to `/etc/hosts` on each LAN machine:

```
192.168.0.128 rain-barrel.hunterandmarykate.org
```

Use `http://`, not `https://` — TLS is normally terminated at Cloudflare, so Traefik only has its self-signed default cert.

> **Don't** add `hunterandmarykate.org` itself to `/etc/hosts`. That bypasses Cloudflare and the browser rejects Traefik's default cert for `/hunter` and `/grafana`.

---

## Gotchas

| Issue | Cause | Fix |
|---|---|---|
| `helmfile apply` fails on fresh cluster with "no matches for kind Alertmanager" | Prometheus Operator CRDs don't exist yet so the diff step can't validate | Run `helmfile -l name=prometheus-operator-crds sync` once first |
| A node's API (6443) or MetalLB memberlist (7946) times out from other nodes, but works locally | UFW on that node (k3s3 runs it) blocks cluster traffic | Allow `192.168.0.0/16`, `10.42.0.0/16`, `10.43.0.0/16` — see Nodes → Firewall |
| k3s on a node crash-loops with `no default routes found in /proc/net/route` | Wi-Fi dropped and took the default route with it; often all nodes at once around 2am (router-side) | Recovers on its own when Wi-Fi returns; long-term fix is wiring the nodes |
| A rejoining server loops on `etcd cluster join failed: duplicate node name found` | Its old etcd member is still registered (e.g. the Node object was deleted but the member wasn't) | On a healthy server: `etcdctl member list`, then `member remove <id>` for only the stale member |
| Traefik loses `192.168.0.128` after `kubectl apply -f manifests/` | A `metallb.universe.tf/address-pool` annotation naming a pool that doesn't exist (the only pool is `ip-pool`) | Don't set `address-pool`; `loadBalancerIPs` alone is enough — already removed |
| Grafana login form always returns 401 | Traefik forwards BasicAuth `Authorization` header to Grafana | `removeHeader: true` on the BasicAuth Middleware — already set |
| Grafana sidecar containers crashloop with "Address already in use" | Both `sc-datasources` and `sc-dashboard` sidecars default to the same healthz port (9003) and share the pod network namespace | Set `HEALTHZ_PORT` to different values per sidecar — already set in values |
| Two Grafana datasources both marked `isDefault` causes provisioning failure | loki-stack auto-creates a datasource ConfigMap with `isDefault: true`, conflicting with Prometheus | `loki.isDefault: false` in loki-stack values — already set |
| `grafana cli admin reset-admin-password` reports success but login still fails | Grafana 13 unified storage: CLI writes to legacy SQLite, auth reads from unified storage | Change password via the Grafana UI instead |
| Grafana's Loki datasource "Test" shows "Unable to connect with Loki", but log queries work | Grafana 13's health check sends `vector(1)+vector(1)`, which Loki 2.6.1 (loki-stack) can't parse | Cosmetic; fixed by migrating off the deprecated `loki-stack` chart to `grafana/loki` |
