.PHONY: bootstrap argocd-password gitea-push teardown use-local

## Switch kubectl to rancher-desktop context.
use-local:
	kubectl config use-context rancher-desktop

## Bootstrap the full local stack (Gitea → ArgoCD → app-of-apps).
## Prerequisites: Rancher Desktop running, dnsmasq configured for *.platform.local.
bootstrap: use-local
	@bash scripts/bootstrap.sh

## Print the ArgoCD initial admin password.
argocd-password:
	@kubectl -n argocd get secret argocd-initial-admin-secret \
		-o jsonpath='{.data.password}' | base64 -d && echo

## Push local changes to Gitea and trigger ArgoCD sync.
## ArgoCD auto-syncs on its poll interval (~3 min), but this forces it immediately.
## Pushes the current HEAD to main on the `local` remote, so this works from
## any feature branch (matches bootstrap.sh behaviour).
gitea-push:
	@git add -A
	@git diff --cached --quiet || git commit -m "chore: local update $$(date +%Y%m%d-%H%M%S)"
	@git push local HEAD:main --force
	@kubectl -n argocd get applications -o name | xargs -I{} kubectl -n argocd patch {} \
		--type merge -p '{"operation":{"initiatedBy":{"username":"make"},"sync":{"revision":"HEAD"}}}' 2>/dev/null || true
	@echo "Pushed and sync triggered."

## Tear down everything except Rancher Desktop itself.
teardown:
	@echo "WARNING: This will delete the argocd, gitea, and external-secrets namespaces."
	@read -p "Continue? [y/N] " confirm && [ "$$confirm" = "y" ]
	helm uninstall argocd -n argocd || true
	helm uninstall gitea -n gitea || true
	helm uninstall external-secrets -n external-secrets || true
	kubectl delete namespace argocd gitea external-secrets --ignore-not-found


