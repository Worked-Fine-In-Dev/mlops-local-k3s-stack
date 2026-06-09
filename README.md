# mlops-local-k3s-stack

A full **local MLOps platform** on a single-node k3s cluster, fully GitOps-managed by ArgoCD and self-hosted by an in-cluster Gitea. Built for, and tested on, **Apple Silicon (M1 / M2 / M3 / M4) macOS**.

> ⚠️ **LOCAL DEVELOPMENT ONLY**  
> This stack uses well-known default passwords and disables auth in places where local convenience > security (e.g. Valkey, Gitea's HTTP registry on localhost). **Do not expose to the public internet.**

Once bootstrapped you get:

- **GitOps control plane** — Gitea (Git server) → ArgoCD (app-of-apps) → everything else
- **ML/AI services** — MLflow, Feast, KServe, Evidently, Phoenix
- **Platform services** — MinIO (S3), Valkey (Redis), Argo Workflows + Events
- **Secrets / SSO** — External Secrets Operator, cert-manager, oauth2-proxy + Gitea OIDC (Dex)
- **Edge / DNS** — Traefik (k3s built-in) with TCP routes, custom CoreDNS for `*.platform.local`

All services are reachable on the Mac at `*.platform.local` hostnames.

---

## Architecture at a glance

```
┌──────────────────────────────────────────────────────────────────┐
│  macOS (Apple Silicon)                                           │
│                                                                  │
│   dnsmasq ──► /etc/resolver/platform.local                       │
│       │                                                          │
│       ▼                                                          │
│   *.platform.local → 127.0.0.1 → Rancher Desktop → Traefik       │
│                                                                  │
│   ┌──────────────────────── k3s (Rancher Desktop) ───────────┐   │
│   │                                                          │   │
│   │   Gitea ──► ArgoCD (app-of-apps) ──► all platform apps   │   │
│   │                                                          │   │
│   │   MLflow • Feast • KServe • Phoenix • Evidently          │   │
│   │   MinIO • Valkey • Argo Workflows + Events               │   │
│   │   External Secrets • cert-manager                        │   │
│   └──────────────────────────────────────────────────────────┘   │
└──────────────────────────────────────────────────────────────────┘
```

---

## Prerequisites

### 1. macOS on Apple Silicon

Tested on macOS 14+ (Sonoma / Sequoia) on M1, M2, M3, and M4 Macs. **At least 16 GB RAM is strongly recommended** — the full stack needs ~10 GB allocated to the VM. 32 GB is comfortable.

### 2. Rancher Desktop (provides k3s + containerd)

The stack expects the `rancher-desktop` kube context. Bootstrap will refuse to run against anything else.

```bash
brew install --cask rancher
```

In Rancher Desktop → **Preferences**:

- **Container Engine**: `containerd` (default)
- **Kubernetes**: enabled, recent stable version (1.29+)
- **Virtual Machine → Hardware**: at least **6 CPU, 10 GB memory, 4 GB swap**, 60 GB disk

Wait for the kube icon to go green, then verify:

```bash
kubectl config use-context rancher-desktop
kubectl get nodes
```

### 3. Homebrew CLI tools

```bash
brew install kubectl helm git curl python@3.11 dnsmasq
```

`bootstrap.sh` uses `python3` for parsing JSON / generating cookie secrets — any Python 3.10+ works.

### 4. Host DNS for `*.platform.local`

The cluster's Ingress hostnames (`gitea.platform.local`, `argocd.platform.local`, `mlflow.platform.local`, …) must resolve to `127.0.0.1` on the Mac. Configure dnsmasq once:

```bash
# Point *.platform.local at the loopback interface
echo 'address=/platform.local/127.0.0.1' \
  | sudo tee -a "$(brew --prefix)/etc/dnsmasq.conf"

# Tell macOS to use dnsmasq for the platform.local TLD
sudo mkdir -p /etc/resolver
echo 'nameserver 127.0.0.1' \
  | sudo tee /etc/resolver/platform.local

# Start dnsmasq as a root service so it can bind :53
sudo brew services start dnsmasq

# Verify
dscacheutil -q host -a name gitea.platform.local   # should return 127.0.0.1
```

---

## Bootstrap

From a clean working directory:

```bash
git clone https://github.com/<your-fork>/mlops-local-k3s-stack.git
cd mlops-local-k3s-stack

make bootstrap
```

`make bootstrap` runs `scripts/bootstrap.sh`, which:

1. Verifies `helm`, `kubectl`, `curl`, `git`, and the `rancher-desktop` context.
2. Patches CoreDNS so `*.platform.local` resolves *inside* the cluster (needed for in-cluster OAuth callbacks).
3. Installs **Gitea** via Helm with admin `platform` / `gitea-local-password` and creates a private `gitops-local` repo.
4. Pushes this checkout to the in-cluster Gitea as the `local` remote.
5. Installs **ArgoCD** via Helm.
6. Registers two **OAuth2 apps** in Gitea (`argocd-dex`, `oauth2-proxy`) and writes the credentials to Kubernetes Secrets.
7. Creates baseline Secrets for **MinIO, MLflow, Phoenix, Feast**, and the ArgoCD repo-cred for Gitea.
8. Applies the root `Application` (app-of-apps) — ArgoCD then syncs everything under `apps/platform/`.

Expect **5–15 minutes** for ArgoCD to finish syncing all apps after bootstrap returns.

Watch it converge:

```bash
kubectl get applications -n argocd -w
```

---

## Accessing the stack

| Service          | URL                                            | Credentials                                       |
| ---------------- | ---------------------------------------------- | ------------------------------------------------- |
| ArgoCD           | http://argocd.platform.local                   | `admin` / `make argocd-password` (or Gitea SSO via Dex) |
| Gitea            | http://gitea.platform.local                    | `platform` / `gitea-local-password`               |
| MinIO console    | http://minio.platform.local                    | Gitea SSO at the edge, then `platform` / `gitea-local-password` |
| MinIO S3 API     | http://minio-api.platform.local                | `platform` / `gitea-local-password` (no SSO)      |
| MLflow           | http://mlflow.platform.local                   | SSO via Gitea on UI, open on `/api/` + `/ajax-api/` |
| Feast UI         | http://feast-ui.platform.local                 | SSO via Gitea (oauth2-proxy)                      |
| Feast API        | http://feast.platform.local                    | SSO via Gitea (oauth2-proxy)                      |
| Phoenix          | http://phoenix.platform.local                  | SSO via Gitea on UI, open on `/v1/*` OTLP paths   |
| Evidently        | http://evidently.platform.local                | SSO via Gitea on UI, open on `/api/`              |
| Argo Workflows   | http://argo-workflows.platform.local           | **none** — unauthenticated; do not expose         |

> SSO works two ways in this stack. **ArgoCD** uses its bundled **Dex** OIDC connector to delegate to Gitea (see [scripts/argocd-values.yaml](scripts/argocd-values.yaml)). Every other SSO-gated service goes through **oauth2-proxy** via the `kube-system-platform-sso@kubernetescrd` Traefik middleware (annotation on the Ingress). To put a new Ingress behind SSO, add that middleware annotation; to expose a programmatic path without SSO, add a second higher-priority Ingress with no middleware (the MLflow / Phoenix / Evidently splits are the reference pattern).

---

## Container registry (optional)

Gitea ships with a built-in OCI registry. Docker (with the containerd-snapshotter used by Rancher Desktop) always requires TLS for arbitrary hostnames but treats `127.0.0.0/8` as insecure unconditionally, so the supported push path is **always via the NodePort** at `localhost:30003`. k3s pulls from `gitea.platform.local` over HTTP using `registries.yaml` written into the VM by the configure script.

One-time setup:

```bash
bash scripts/configure-gitea-registry.sh
```

Then build and push:

```bash
# Build with the gitea.platform.local tag (this is the tag k3s will pull from)
docker build -t gitea.platform.local/platform/my-image:latest .

# Push via the helper — it re-tags to localhost:30003 and pushes for you
bash scripts/gitea-push.sh platform/my-image:latest
```

Reference it from a pod manifest using the original tag:

```yaml
image: gitea.platform.local/platform/my-image:latest
```

`configure-gitea-registry.sh`:

- Applies the `gitea-registry-nodeport` Service so the registry is reachable at `localhost:30003`.
- Writes `/etc/rancher/k3s/registries.yaml` inside the Lima VM so k3s can pull from `gitea.platform.local` over HTTP.
- Restarts k3s to reload the registry config.

---

## Bring your own workload

This repo intentionally ships only the **platform** — there are no example models, feature views, or serving manifests included. To run your own workload:

1. **Add an ArgoCD `Application`** under `apps/platform/` pointing at a new manifest directory under `manifests/` (or at any other Git repo).
2. **Register it** by adding the new app to [root/kustomization.yaml](root/kustomization.yaml) so the app-of-apps picks it up.
3. **Build and push your image** to the in-cluster Gitea registry — see [Container registry](#container-registry-optional) above.
4. **Wire it to platform services** using the in-cluster service DNS:
   - MLflow tracking:    `http://mlflow.mlflow.svc.cluster.local:5000`
   - MinIO S3:           `http://minio.minio.svc.cluster.local:9000` (`minio-credentials` Secret)
   - Feast HTTP API:     `http://feast-feature-server.feast.svc.cluster.local`
   - Feast registry DSN: `postgresql+psycopg://feast:<password>@feast-postgresql.feast.svc.cluster.local:5432/feast_registry`
   - Valkey (Redis):     `valkey.valkey.svc.cluster.local:6379`
   - Phoenix UI:         `http://phoenix.phoenix.svc.cluster.local:6006`
   - Phoenix OTLP/gRPC:  `phoenix.phoenix.svc.cluster.local:4317`
5. **Commit and push** with `make gitea-push` — ArgoCD will sync your new app within ~3 minutes.

### Host TCP access to platform databases

Traefik exposes two extra TCP entrypoints on the Mac so you can connect from local SDKs / clients without `kubectl port-forward`:

| Host endpoint     | Cluster target                    | Use case                                |
| ----------------- | --------------------------------- | --------------------------------------- |
| `localhost:5432`  | `feast-postgresql` in `feast`     | Feast SDK / `psql` to the Feast registry |
| `localhost:6379`  | `valkey` in `valkey`              | Any Redis client to the Valkey online store |

The entrypoints are defined in [manifests/traefik-tcp/helmchartconfig.yaml](manifests/traefik-tcp/helmchartconfig.yaml) and the routing in [manifests/feast/feast-postgresql-tcp.yaml](manifests/feast/feast-postgresql-tcp.yaml) and [manifests/valkey/valkey-tcp.yaml](manifests/valkey/valkey-tcp.yaml).

---

## Day-to-day workflow

Edit a manifest under `apps/`, `manifests/`, or `values/`, then:

```bash
make gitea-push
```

This commits, pushes to the in-cluster Gitea, and nudges ArgoCD to sync immediately (otherwise it polls every ~3 minutes).

Useful one-liners:

```bash
make use-local         # switch kubectl back to rancher-desktop
make argocd-password   # print the ArgoCD admin password
kubectl get applications -n argocd      # check sync status
kubectl logs -n argocd deploy/argocd-repo-server -f   # debug repo issues
```

---

## Teardown

```bash
make teardown          # removes ArgoCD, Gitea, external-secrets
```

To nuke everything including persistent data, use Rancher Desktop → **Troubleshooting → Reset Kubernetes**.

---

## Repository layout

```
apps/platform/      ArgoCD Application manifests (one per platform component)
bases/projects/     ArgoCD AppProject + the platform Application umbrella
manifests/          Raw Kubernetes manifests synced by the Applications
values/             Helm values used by ArgoCD Applications that wrap charts
root/               app-of-apps kustomization — the single entry point ArgoCD watches
scripts/            bootstrap.sh and friends (Gitea registry, secret helpers)
```

---

## Troubleshooting

**`*.platform.local` returns NXDOMAIN.**
Re-check dnsmasq: `sudo brew services restart dnsmasq` and confirm `/etc/resolver/platform.local` exists. `scutil --dns | grep platform.local` should list your loopback resolver.

**ArgoCD can't reach the Gitea repo.**
Inspect the `gitea-repo-creds` Secret in the `argocd` namespace; it should have a `password` field containing the API token created during bootstrap. Re-run `make bootstrap` — it's idempotent.

**Docker push to `gitea.platform.local` fails with TLS error.**
This is expected — Docker requires TLS for arbitrary hostnames. Use [scripts/gitea-push.sh](scripts/gitea-push.sh), which pushes via `localhost:30003` (where Docker's built-in insecure-loopback rule applies). Make sure you've run [scripts/configure-gitea-registry.sh](scripts/configure-gitea-registry.sh) first to create the NodePort.

**Pods stuck `Pending` with `Insufficient memory`.**
Bump the Rancher Desktop VM memory in Preferences → Virtual Machine → Hardware.

**An ArgoCD app is `OutOfSync` and won't self-heal.**
Open it in the UI and check the diff — often a CRD wasn't installed yet. Re-sync after `cert-manager` / `kserve-crd` are healthy.

---

## License

See [LICENSE](LICENSE).
