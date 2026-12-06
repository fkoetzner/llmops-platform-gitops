CLUSTER_NAME := llmops-cluster
K3D_CONFIG := infrastructure/k3d/k3d-config.yaml
ARGOCD_NS := argocd
INFISICAL_NS := infisical

.PHONY: help up down bootstrap argocd-pw

help: ## Zeigt alle verfügbaren Befehle an
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-15s\033[0m %s\n", $$1, $$2}'

up: ## Erstellt den k3d-Cluster
	k3d cluster create --config $(K3D_CONFIG)

down: ## Löscht den k3d-Cluster komplett
	k3d cluster delete $(CLUSTER_NAME)

bootstrap: ## Installiert ArgoCD, generiert Infisical Bootstrap-Secrets und startet GitOps
	@echo "1. Erstelle Namespaces..."
	kubectl create namespace $(ARGOCD_NS) --dry-run=client -o yaml | kubectl apply -f -
	kubectl create namespace $(INFISICAL_NS) --dry-run=client -o yaml | kubectl apply -f -

	@echo "2. Erstelle initiale Infisical-Secrets (falls nicht vorhanden)..."
	@if ! kubectl get secret infisical-secrets -n infisical >/dev/null 2>&1; then \
		DB_PASS=$$(openssl rand -hex 16); \
		REDIS_PASS=$$(openssl rand -hex 16); \
		kubectl create secret generic infisical-secrets -n infisical \
			--from-literal=ENCRYPTION_KEY=$$(openssl rand -hex 16) \
			--from-literal=AUTH_SECRET=$$(openssl rand -base64 32) \
			--from-literal=SITE_URL="http://infisical.localhost:8080" \
			--from-literal=DB_CONNECTION_URI="postgresql://infisical:$$DB_PASS@postgresql:5432/infisical" \
			--from-literal=REDIS_URL="redis://:$$REDIS_PASS@redis-master:6379" \
			--from-literal=password=$$DB_PASS \
			--from-literal=postgres-password=$$DB_PASS \
			--from-literal=redis-password=$$REDIS_PASS; \
	else \
		echo "infisical-secrets existiert bereits – überspringe Generierung."; \
	fi
	@echo "3. Installiere ArgoCD..."
	kubectl apply --server-side --force-conflicts -n $(ARGOCD_NS) -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
	@echo "Warte auf ArgoCD Server..."
	kubectl wait --for=condition=available --timeout=600s deployment/argocd-server -n $(ARGOCD_NS)

	@echo "Erlaube ArgoCD mit http..."
	kubectl patch deployment argocd-server -n argocd --type='json' \
  		-p='[{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--insecure"}]'


	@echo "4. Starte Root-App (GitOps)..."
	kubectl apply -f bootstrap/root-app.yaml
	@$(MAKE) argocd-pw

argocd-pw: ## Gibt das initiale ArgoCD Admin-Passwort aus
	@echo "\nArgoCD Admin Passwort:"
	@kubectl -n $(ARGOCD_NS) get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo "\n"

