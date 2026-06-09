#!/usr/bin/env bash
# gitea-push.sh — push a Docker image to the local Gitea registry.
#
# Usage:
#   bash scripts/gitea-push.sh <image-name>:<tag>
#
#   <image-name> is the local name WITHOUT the registry prefix, e.g.
#     platform/my-app:latest
#
# Why localhost:30003?
#   Docker with containerd-snapshotter ignores daemon.json's insecure-registries
#   for push operations.  Docker ALWAYS treats 127.0.0.0/8 as insecure.
#   Gitea is exposed on NodePort 30003; Rancher Desktop forwards it to the
#   Mac's localhost automatically.  The image ends up in Gitea under the same
#   namespace/name:tag regardless of which push hostname was used.
#
# k3s pulls from gitea.platform.local (configured in registries.yaml by
# configure-gitea-registry.sh), so pod manifests should still use:
#   image: gitea.platform.local/platform/<image-name>:<tag>
set -euo pipefail

IMAGE="${1:-}"
if [[ -z "$IMAGE" ]]; then
  echo "Usage: $0 <image-name>:<tag>"
  echo "  e.g. $0 platform/my-app:latest"
  exit 1
fi

GITEA_USER="platform"
GITEA_PASS="gitea-local-password"
NODEPORT="localhost:30003"
GITEA_HOST="gitea.platform.local"

SRC_TAG="${GITEA_HOST}/${IMAGE}"
PUSH_TAG="${NODEPORT}/${IMAGE}"

echo "==> Verifying Gitea NodePort is reachable..."
if ! curl -s -o /dev/null -w "%{http_code}" "http://${NODEPORT}/v2/" | grep -qE "^(200|401)$"; then
  echo "ERROR: Cannot reach Gitea at ${NODEPORT}."
  echo "  Make sure the NodePort service is deployed:"
  echo "    kubectl apply -f manifests/gitea/registry-nodeport.yaml"
  exit 1
fi

echo "==> Logging in to ${NODEPORT}..."
echo "${GITEA_PASS}" | docker login "${NODEPORT}" -u "${GITEA_USER}" --password-stdin

echo "==> Tagging ${SRC_TAG} → ${PUSH_TAG}..."
docker tag "${SRC_TAG}" "${PUSH_TAG}"

echo "==> Pushing ${PUSH_TAG}..."
docker push "${PUSH_TAG}"

echo ""
echo "Done. Image available in Gitea at:"
echo "  http://${GITEA_HOST}/${GITEA_USER}/$(echo "$IMAGE" | cut -d/ -f2- | cut -d: -f1)"
echo ""
echo "k3s will pull it from: ${GITEA_HOST}/${IMAGE}"
