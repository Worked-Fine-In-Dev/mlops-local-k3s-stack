#!/usr/bin/env bash
# configure-gitea-registry.sh
# One-time setup for the local Gitea container registry:
#   - Writes /etc/rancher/k3s/registries.yaml so k3s can pull images over HTTP
#   - Applies the gitea-registry-nodeport NodePort service (port 30003) so
#     Docker on the Mac can push images without TLS
#
# Why NodePort instead of insecure-registries in daemon.json?
#   Docker with containerd-snapshotter (Rancher Desktop default) delegates push
#   to its managed containerd instance, which ignores daemon.json's
#   insecure-registries.  Docker ALWAYS treats 127.0.0.0/8 as insecure.
#   Rancher Desktop automatically forwards NodePort services to the Mac's
#   localhost, so localhost:30003 reaches Gitea without any TLS setup.
#
# Run once, before your first docker push. Safe to re-run.
set -euo pipefail

REGISTRY="gitea.platform.local"
GITEA_USER="platform"
GITEA_PASS="gitea-local-password"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ---------------------------------------------------------------------------
# 1. NodePort service — expose Gitea registry at localhost:30003 for docker push
# ---------------------------------------------------------------------------
echo "==> Applying Gitea registry NodePort (localhost:30003)..."
kubectl apply -f "${REPO_ROOT}/manifests/gitea/registry-nodeport.yaml"
echo "  Waiting for NodePort to become ready..."
sleep 5

# Verify it's reachable
HTTP=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:30003/v2/" 2>/dev/null || echo "000")
if [[ "$HTTP" == "200" || "$HTTP" == "401" ]]; then
  echo "  NodePort reachable at localhost:30003 (HTTP $HTTP — OK)."
else
  echo "  WARN: localhost:30003 returned HTTP $HTTP — Rancher Desktop may need a moment to forward the port."
fi

# ---------------------------------------------------------------------------
# 2. k3s-side — /etc/rancher/k3s/registries.yaml (HTTP pull from gitea.platform.local)
# ---------------------------------------------------------------------------
echo "==> Writing /etc/rancher/k3s/registries.yaml inside the Lima VM..."
rdctl shell -- sudo sh -c "cat > /etc/rancher/k3s/registries.yaml" <<EOF
mirrors:
  ${REGISTRY}:
    endpoint:
      - "http://${REGISTRY}"
configs:
  "${REGISTRY}":
    auth:
      username: ${GITEA_USER}
      password: ${GITEA_PASS}
EOF
echo "  registries.yaml written."

# Restart k3s so containerd picks up the new registry config.
# Rancher Desktop's Lima VM uses OpenRC (not systemd).
echo "==> Restarting k3s to reload registry config..."
if rdctl shell -- sudo rc-service k3s restart 2>/dev/null; then
  echo "  k3s restarted via OpenRC."
elif rdctl shell -- sudo /etc/init.d/k3s restart 2>/dev/null; then
  echo "  k3s restarted via init.d."
else
  echo "  Sending SIGHUP to k3s..."
  rdctl shell -- sudo pkill -HUP k3s 2>/dev/null || \
    echo "  WARN: could not signal k3s; you may need to restart Rancher Desktop."
fi
echo "  Waiting for k3s API to come back..."
sleep 15
kubectl wait --for=condition=Ready node --all --timeout=90s
echo "  k3s ready."

# ---------------------------------------------------------------------------
# 3. Verify Gitea HTTP registry is reachable from the Mac
# ---------------------------------------------------------------------------
echo "==> Verifying Gitea registry is reachable via gitea.platform.local..."
HTTP=$(curl -s -o /dev/null -w "%{http_code}" "http://${REGISTRY}/v2/" 2>/dev/null || echo "000")
if [[ "$HTTP" == "200" || "$HTTP" == "401" ]]; then
  echo "  OK (HTTP $HTTP)."
else
  echo "  WARN: ${REGISTRY}/v2/ returned HTTP $HTTP — check Gitea and DNS."
fi

echo ""
echo "Done. Push images using the wrapper script:"
echo ""
echo "  # Build (tag for gitea.platform.local — used in k8s manifests):"
echo "  docker build -t ${REGISTRY}/platform/<image>:<tag> ."
echo ""
echo "  # Push via NodePort (no TLS required):"
echo "  bash scripts/gitea-push.sh platform/<image>:<tag>"
