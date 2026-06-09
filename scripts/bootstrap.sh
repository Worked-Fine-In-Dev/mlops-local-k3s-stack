#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GITEA_USER="platform"
GITEA_PASS="gitea-local-password"
GITEA_URL="http://gitea.platform.local"
GITEA_REPO="gitops-local"

# ---------------------------------------------------------------------------
# ⚠️  SECURITY WARNING — MUST READ
# ---------------------------------------------------------------------------
cat << 'WARN'
╔════════════════════════════════════════════════════════════════════════╗
║                    ⚠️  LOCAL DEVELOPMENT ONLY ⚠️                       ║
║                                                                        ║
║  This stack uses well-known default passwords and disables auth in    ║
║  places where convenience > security (e.g. Valkey, Gitea registry).   ║
║                                                                        ║
║  ❌ DO NOT EXPOSE TO THE PUBLIC INTERNET ❌                           ║
║                                                                        ║
║  Proceed only if this will run on a private, isolated network.        ║
╚════════════════════════════════════════════════════════════════════════╝
WARN

read -p "Type 'yes' to acknowledge and continue: " confirm
if [[ "$confirm" != "yes" ]]; then
  echo "Aborted."
  exit 1
fi
echo

# ---------------------------------------------------------------------------
# 0. Preflight checks
# ---------------------------------------------------------------------------
echo "==> Checking prerequisites..."
for cmd in helm kubectl curl git; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: '$cmd' not found in PATH" >&2
    exit 1
  fi
done

# Switch to the rancher-desktop context — refuse to run against anything else.
CURRENT_CTX=$(kubectl config current-context 2>/dev/null || true)
if [[ "$CURRENT_CTX" != "rancher-desktop" ]]; then
  echo "==> Switching kubectl context from '$CURRENT_CTX' to 'rancher-desktop'..."
  kubectl config use-context rancher-desktop
fi

if ! kubectl cluster-info &>/dev/null; then
  echo "ERROR: Cannot reach rancher-desktop cluster. Is Rancher Desktop running and Kubernetes enabled?" >&2
  exit 1
fi

# Safety guard: refuse to bootstrap if we're still on a non-local cluster.
CLUSTER_HOST=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
if [[ "$CLUSTER_HOST" != *"127.0.0.1"* && "$CLUSTER_HOST" != *"localhost"* && "$CLUSTER_HOST" != *"rancher"* ]]; then
  echo "ERROR: Cluster endpoint '$CLUSTER_HOST' does not look local. Aborting to protect the remote cluster." >&2
  exit 1
fi

# Warn if *.platform.local doesn't resolve yet, but don't abort —
# the resolver file may need a moment after dnsmasq restart.
if ! ping -c1 -W1 argocd.platform.local &>/dev/null 2>&1; then
  echo "WARN: argocd.platform.local does not resolve yet. If this is a first run, ensure:"
  echo "  sudo brew services restart dnsmasq"
  echo "  sudo mkdir -p /etc/resolver && echo 'nameserver 127.0.0.1' | sudo tee /etc/resolver/platform.local"
  echo "Continuing — Gitea and ArgoCD will be installed; Ingress hostnames become accessible after DNS is active."
fi

# ---------------------------------------------------------------------------
# 0.5. Patch CoreDNS so *.platform.local resolves inside the cluster
# ---------------------------------------------------------------------------
# Dex (inside ArgoCD) and oauth2-proxy need to resolve gitea.platform.local
# server-side. The host dnsmasq isn't reachable from inside the k3s cluster,
# so we add rewrite rules to CoreDNS that map *.platform.local to the equivalent
# Kubernetes service. This lets us use a single baseURL for both browser
# redirects and server-side token exchange.
echo "==> Patching CoreDNS for in-cluster *.platform.local resolution..."
CURRENT_COREFILE=$(kubectl get configmap coredns -n kube-system -o jsonpath='{.data.Corefile}')
if echo "$CURRENT_COREFILE" | grep -q "platform.local"; then
  echo "  CoreDNS already has platform.local rewrites, skipping"
else
  NEW_COREFILE=$(echo "$CURRENT_COREFILE" | python3 -c '
import sys, re
content = sys.stdin.read()
rewrites = (
    "    rewrite name exact gitea.platform.local traefik.kube-system.svc.cluster.local\n"
    "    rewrite name exact argocd.platform.local argocd-server.argocd.svc.cluster.local\n"
    "    rewrite name exact oauth2-proxy.platform.local oauth2-proxy.oauth2-proxy.svc.cluster.local\n"
)
# Insert rewrites before the kubernetes plugin line (preserves existing indentation)
content = re.sub(r"(^\s*kubernetes\s)", rewrites + r"\1", content, count=1, flags=re.MULTILINE)
sys.stdout.write(content)
')
  kubectl create configmap coredns -n kube-system \
    --from-literal=Corefile="$NEW_COREFILE" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl rollout restart deployment/coredns -n kube-system
  kubectl rollout status deployment/coredns -n kube-system --timeout=60s
  echo "  CoreDNS patched with platform.local rewrites"
fi

# Also create the coredns-custom ConfigMap with the same rewrite rules.
# Unlike the k3s-managed `coredns` ConfigMap, this one is NOT touched by the
# k3s addon reconciler, so it persists across cluster restarts. CoreDNS picks
# it up via `import /etc/coredns/custom/*.override` in the main Corefile.
# ArgoCD will also manage it after bootstrap (apps/platform/coredns-custom.yaml).
echo "==> Ensuring coredns-custom ConfigMap for persistent *.platform.local resolution..."
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: coredns-custom
  namespace: kube-system
data:
  platform.override: |
    rewrite name exact gitea.platform.local traefik.kube-system.svc.cluster.local
    rewrite name exact argocd.platform.local argocd-server.argocd.svc.cluster.local
    rewrite name exact oauth2-proxy.platform.local oauth2-proxy.oauth2-proxy.svc.cluster.local
    rewrite name exact minio.platform.local traefik.kube-system.svc.cluster.local
    rewrite name exact minio-api.platform.local traefik.kube-system.svc.cluster.local
    rewrite name exact argo-workflows.platform.local traefik.kube-system.svc.cluster.local
YAML
echo "  coredns-custom ConfigMap applied"

# ---------------------------------------------------------------------------
# 1. Install Gitea
# ---------------------------------------------------------------------------
echo "==> Installing Gitea..."
helm repo add gitea-charts https://dl.gitea.com/charts/ --force-update
helm upgrade --install gitea gitea-charts/gitea \
  --namespace gitea \
  --create-namespace \
  --values "$REPO_ROOT/scripts/gitea-values.yaml" \
  --wait \
  --timeout 5m

echo "==> Waiting for Gitea to be ready..."
kubectl rollout status deployment/gitea -n gitea --timeout=3m

# ---------------------------------------------------------------------------
# 2. Create Gitea repo via API (under the user account directly)
# ---------------------------------------------------------------------------
echo "==> Creating Gitea repo '$GITEA_USER/$GITEA_REPO'..."

# Create repo under the user account (ignore 409 = already exists)
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "$GITEA_URL/api/v1/user/repos" \
  -u "$GITEA_USER:$GITEA_PASS" \
  -H "Content-Type: application/json" \
  -d "{\"name\":\"$GITEA_REPO\",\"private\":true,\"auto_init\":false,\"default_branch\":\"main\"}")
if [[ "$HTTP_STATUS" != "201" && "$HTTP_STATUS" != "409" ]]; then
  echo "ERROR: Gitea repo creation returned HTTP $HTTP_STATUS" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. Create Gitea API token for ArgoCD
# ---------------------------------------------------------------------------
echo "==> Creating Gitea token for ArgoCD..."
# Delete token if it already exists (idempotent re-runs)
TOKEN_ID=$(curl -sf "$GITEA_URL/api/v1/users/$GITEA_USER/tokens" \
  -u "$GITEA_USER:$GITEA_PASS" | python3 -c "
import sys, json
tokens = json.load(sys.stdin)
for t in tokens:
    if t.get('name') == 'argocd-local':
        print(t['id'])
        break
" 2>/dev/null || true)
if [[ -n "$TOKEN_ID" ]]; then
  curl -sf -X DELETE "$GITEA_URL/api/v1/users/$GITEA_USER/tokens/$TOKEN_ID" \
    -u "$GITEA_USER:$GITEA_PASS" || true
  echo "  Deleted existing token (id=$TOKEN_ID)"
fi

GITEA_TOKEN=$(curl -sf \
  -X POST "$GITEA_URL/api/v1/users/$GITEA_USER/tokens" \
  -u "$GITEA_USER:$GITEA_PASS" \
  -H "Content-Type: application/json" \
  -d '{"name":"argocd-local","scopes":["read:repository"]}' \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['sha1'])" 2>/dev/null || true)

if [[ -z "$GITEA_TOKEN" ]]; then
  echo "ERROR: Failed to create Gitea API token" >&2
  exit 1
fi
echo "  Token created successfully"

# ---------------------------------------------------------------------------
# 4. Push this repo to Gitea
# ---------------------------------------------------------------------------
echo "==> Pushing local repo to Gitea..."
cd "$REPO_ROOT"

GITEA_REMOTE="http://${GITEA_USER}:${GITEA_PASS}@gitea.platform.local/${GITEA_USER}/${GITEA_REPO}.git"

if git remote get-url local &>/dev/null; then
  git remote set-url local "$GITEA_REMOTE"
else
  git remote add local "$GITEA_REMOTE"
fi

git add -A
git diff --cached --quiet || git commit -m "chore: initial local bootstrap commit"
git push local main --force 2>/dev/null || git push local HEAD:main --force

# ---------------------------------------------------------------------------
# 5. Install ArgoCD
# ---------------------------------------------------------------------------
echo "==> Installing ArgoCD..."
helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --values "$REPO_ROOT/scripts/argocd-values.yaml" \
  --wait \
  --timeout 5m

# ---------------------------------------------------------------------------
# 5.5. Register Gitea OAuth2 apps + create credentials secrets
# ---------------------------------------------------------------------------
# Creates two OAuth2 apps in Gitea:
#   oauth2-proxy  — for the ForwardAuth ForwardAuth SSO gateway
#   argocd-dex    — for ArgoCD's built-in Dex OIDC connector
# Secrets are stored in Kubernetes and referenced by the services at runtime.
echo "==> Registering Gitea OAuth2 apps..."

_register_oauth2_app() {
  local app_name="$1"
  local redirect_uri="$2"

  # Delete existing app (idempotent — can't retrieve secret after creation)
  local existing_id
  existing_id=$(curl -sf "$GITEA_URL/api/v1/user/applications/oauth2" \
    -u "$GITEA_USER:$GITEA_PASS" \
    | python3 -c "
import sys, json
for a in json.load(sys.stdin):
    if a.get('name') == '${app_name}':
        print(a['id']); break
" 2>/dev/null || true)

  if [[ -n "$existing_id" ]]; then
    curl -sf -X DELETE "$GITEA_URL/api/v1/user/applications/oauth2/$existing_id" \
      -u "$GITEA_USER:$GITEA_PASS" >/dev/null || true
    echo "  Deleted existing OAuth2 app '$app_name' (id=$existing_id)"
  fi

  curl -sf \
    -X POST "$GITEA_URL/api/v1/user/applications/oauth2" \
    -u "$GITEA_USER:$GITEA_PASS" \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"$app_name\",\"redirect_uris\":[\"$redirect_uri\"],\"confidential_client\":true}"
}

echo "  Registering oauth2-proxy app..."
PROXY_RESP=$(_register_oauth2_app "oauth2-proxy" "http://oauth2-proxy.platform.local/oauth2/callback")
OAUTH2_PROXY_CLIENT_ID=$(echo "$PROXY_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['client_id'])")
OAUTH2_PROXY_CLIENT_SECRET=$(echo "$PROXY_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['client_secret'])")
echo "  oauth2-proxy client_id=$OAUTH2_PROXY_CLIENT_ID"

echo "  Registering argocd-dex app..."
DEX_RESP=$(_register_oauth2_app "argocd-dex" "http://argocd.platform.local/api/dex/callback")
ARGOCD_DEX_CLIENT_ID=$(echo "$DEX_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['client_id'])")
ARGOCD_DEX_CLIENT_SECRET=$(echo "$DEX_RESP" | python3 -c "import sys,json; print(json.load(sys.stdin)['client_secret'])")
echo "  argocd-dex client_id=$ARGOCD_DEX_CLIENT_ID"

COOKIE_SECRET=$(python3 -c "import secrets,base64; print(base64.urlsafe_b64encode(secrets.token_bytes(32)).decode())")

echo "  Creating oauth2-proxy-credentials secret..."
kubectl create namespace oauth2-proxy --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic oauth2-proxy-credentials \
  --namespace oauth2-proxy \
  --from-literal=client-id="$OAUTH2_PROXY_CLIENT_ID" \
  --from-literal=client-secret="$OAUTH2_PROXY_CLIENT_SECRET" \
  --from-literal=cookie-secret="$COOKIE_SECRET" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "  Creating dex-gitea-secret..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic dex-gitea-secret \
  --namespace argocd \
  --from-literal=client-id="$ARGOCD_DEX_CLIENT_ID" \
  --from-literal=client-secret="$ARGOCD_DEX_CLIENT_SECRET" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl label secret -n argocd dex-gitea-secret app.kubernetes.io/part-of=argocd --overwrite

# ---------------------------------------------------------------------------
# 5.6 Create MinIO + MLflow secrets
# ---------------------------------------------------------------------------
echo "==> Creating MinIO credentials secret..."
# Mirror Gitea admin creds for SSO-like single-credential UX (MinIO console SSO
# button is hardcoded off in console v1.7.7; sharing creds is the workaround).
MINIO_ROOT_USER="${MINIO_ROOT_USER:-platform}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-gitea-local-password}"
kubectl create namespace minio --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic minio-credentials \
  --namespace minio \
  --from-literal=rootUser="$MINIO_ROOT_USER" \
  --from-literal=rootPassword="$MINIO_ROOT_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Creating Feast secrets..."
kubectl create namespace feast --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic minio-credentials \
  --namespace feast \
  --from-literal=rootUser="$MINIO_ROOT_USER" \
  --from-literal=rootPassword="$MINIO_ROOT_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Creating MLflow secrets..."
kubectl create namespace mlflow --dry-run=client -o yaml | kubectl apply -f -
# MLflow S3 credentials (same user as MinIO root)
kubectl create secret generic mlflow-s3-credentials \
  --namespace mlflow \
  --from-literal=AWS_ACCESS_KEY_ID="$MINIO_ROOT_USER" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -
# MLflow PostgreSQL credentials
MLFLOW_DB_PASSWORD="${MLFLOW_DB_PASSWORD:-$(openssl rand -base64 18)}"
MLFLOW_DB_POSTGRES_PASSWORD="${MLFLOW_DB_POSTGRES_PASSWORD:-$(openssl rand -base64 18)}"
kubectl create secret generic mlflow-db-credentials \
  --namespace mlflow \
  --from-literal=password="$MLFLOW_DB_PASSWORD" \
  --from-literal=postgres-password="$MLFLOW_DB_POSTGRES_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

# MLflow backend store URI (combines db credentials into a connection string)
kubectl create secret generic mlflow-db-uri \
  --namespace mlflow \
  --from-literal=uri="postgresql+psycopg://mlflow:${MLFLOW_DB_PASSWORD}@mlflow-postgresql:5432/mlflow" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Creating Phoenix secrets..."
kubectl create namespace phoenix --dry-run=client -o yaml | kubectl apply -f -
PHOENIX_DB_PASSWORD="${PHOENIX_DB_PASSWORD:-$(openssl rand -base64 18)}"
kubectl create secret generic phoenix-db-credentials \
  --namespace phoenix \
  --from-literal=password="$PHOENIX_DB_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic phoenix-db-uri \
  --namespace phoenix \
  --from-literal=uri="postgresql://phoenix:${PHOENIX_DB_PASSWORD}@phoenix-postgresql:5432/phoenix" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Creating Feast secrets..."
kubectl create namespace feast --dry-run=client -o yaml | kubectl apply -f -
# Feast PostgreSQL credentials
FEAST_DB_PASSWORD="${FEAST_DB_PASSWORD:-$(openssl rand -base64 18)}"
kubectl create secret generic feast-db-credentials \
  --namespace feast \
  --from-literal=password="$FEAST_DB_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

# Feast S3 credentials (reuse MinIO root creds — same bucket-access pattern as MLflow)
kubectl create secret generic feast-s3-credentials \
  --namespace feast \
  --from-literal=AWS_ACCESS_KEY_ID="$MINIO_ROOT_USER" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$MINIO_ROOT_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

# Feast feature_store.yaml — stored as a Secret because it contains the DB password
# The online store points at Valkey; the offline store at MinIO via S3 compatibility.
kubectl create secret generic feast-feature-store \
  --namespace feast \
  --from-literal=feature_store.yaml="$(cat <<EOF
project: platform_stack
registry:
  registry_type: sql
  path: postgresql+psycopg://feast:${FEAST_DB_PASSWORD}@feast-postgresql.feast.svc:5432/feast_registry
online_store:
  type: redis
  redis_type: redis
  connection_string: valkey.valkey.svc.cluster.local:6379
offline_store:
  type: file
entity_key_serialization_version: 3
EOF
)" \
  --dry-run=client -o yaml | kubectl apply -f -

# Re-apply ArgoCD with Dex config now that the secret exists
echo "==> Upgrading ArgoCD to activate Dex SSO..."
helm upgrade argocd argo/argo-cd \
  --namespace argocd \
  --values "$REPO_ROOT/scripts/argocd-values.yaml" \
  --wait --timeout 3m

# ---------------------------------------------------------------------------
# 6. Create ArgoCD repo-creds secret for Gitea
# ---------------------------------------------------------------------------
echo "==> Creating ArgoCD repo-creds secret for Gitea..."
kubectl create secret generic gitea-repo-creds \
  --namespace argocd \
  --from-literal=url="http://gitea-http.gitea.svc:3000/${GITEA_USER}/${GITEA_REPO}" \
  --from-literal=username="$GITEA_USER" \
  --from-literal=password="${GITEA_TOKEN:-$GITEA_PASS}" \
  --dry-run=client -o yaml \
  | kubectl annotate --local -f - \
      "managed-by=argocd.argoproj.io" \
      -o yaml \
  | kubectl label --local -f - \
      "argocd.argoproj.io/secret-type=repository" \
      -o yaml \
  | kubectl apply -f -

# ---------------------------------------------------------------------------
# 7. Apply root Application (app-of-apps)
# ---------------------------------------------------------------------------
echo "==> Applying root ArgoCD Application..."
kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: root
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: http://gitea-http.gitea.svc:3000/${GITEA_USER}/${GITEA_REPO}
    targetRevision: main
    path: root
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

echo ""
echo "==> Bootstrap complete!"
echo ""
echo "    ArgoCD:  http://argocd.platform.local"
echo "    Gitea:   http://gitea.platform.local"
echo ""
echo "    ArgoCD admin password:"
echo "    $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
echo ""
echo "    Gitea admin: platform / gitea-local-password"
