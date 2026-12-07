-include .env
export

CLUSTER_NAME := llmops-cluster
K3D_CONFIG := infrastructure/k3d/k3d-config.yaml
ARGOCD_NS := argocd
INFISICAL_NS := infisical

# Liest automatisch die Git-URL des aktuellen Repos aus & wandelt SSH in HTTPS um
GIT_REPO_URL ?= $(shell git config --get remote.origin.url | sed -E 's|^git@([^:]+):|https://\1/|; s|\.git$$||').git
GIT_REVISION ?= main

# Infisical Bootstrap Defaults (werden durch .env überschrieben, falls gesetzt)
INFISICAL_URL ?= http://infisical.localhost:8080
INFISICAL_ADMIN_EMAIL ?= admin@llmops.local
INFISICAL_ADMIN_PASSWORD ?= SuperSecretAdmin123!
INFISICAL_ORG_NAME ?= llmops-org
INFISICAL_PROJECT_NAME ?= llmops

.PHONY: help up down bootstrap init-infisical argocd-pw

help: ## Zeigt alle verfügbaren Befehle an
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-18s\033[0m %s\n", $$1, $$2}'

up: ## Erstellt den k3d-Cluster
	k3d cluster create --config $(K3D_CONFIG)

down: ## Löscht den k3d-Cluster komplett
	k3d cluster delete $(CLUSTER_NAME)

bootstrap: ## Installiert ArgoCD, startet GitOps mit dynamischer Repo-URL & richtet Infisical ein
	@echo "--> Verwende Git Repository: $(GIT_REPO_URL) (Branch: $(GIT_REVISION))"
	@echo "1. Erstelle Namespaces..."
	@kubectl create namespace $(ARGOCD_NS) --dry-run=client -o yaml | kubectl apply -f -
	@kubectl create namespace $(INFISICAL_NS) --dry-run=client -o yaml | kubectl apply -f -

	@echo "2. Erstelle initiale Infisical-Secrets (falls nicht vorhanden)..."
	@if ! kubectl get secret infisical-secrets -n $(INFISICAL_NS) >/dev/null 2>&1; then \
		DB_PASS=$$(openssl rand -hex 16); \
		REDIS_PASS=$$(openssl rand -hex 16); \
		kubectl create secret generic infisical-secrets -n $(INFISICAL_NS) \
			--from-literal=ENCRYPTION_KEY=$$(openssl rand -hex 16) \
			--from-literal=AUTH_SECRET=$$(openssl rand -base64 32) \
			--from-literal=SITE_URL="$(INFISICAL_URL)" \
			--from-literal=DB_CONNECTION_URI="postgresql://infisical:$$DB_PASS@postgresql:5432/infisical" \
			--from-literal=REDIS_URL="redis://:$$REDIS_PASS@redis-master:6379" \
			--from-literal=password=$$DB_PASS \
			--from-literal=postgres-password=$$DB_PASS \
			--from-literal=redis-password=$$REDIS_PASS; \
	else \
		echo "    infisical-secrets existiert bereits – überspringe Generierung."; \
	fi

	@echo "3. Installiere ArgoCD..."
	@kubectl apply --server-side --force-conflicts -n $(ARGOCD_NS) -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
	@echo "    Warte auf ArgoCD Server..."
	@kubectl wait --for=condition=available --timeout=600s deployment/argocd-server -n $(ARGOCD_NS)

	@echo "    Erlaube ArgoCD mit http (--insecure)..."
	@kubectl patch deployment argocd-server -n $(ARGOCD_NS) --type='json' \
		-p='[{"op": "add", "path": "/spec/template/spec/containers/0/args/-", "value": "--insecure"}]'

	@echo "4. Starte Root-App (GitOps)..."
	@kubectl apply -f bootstrap/root-app.yaml

	@$(MAKE) init-infisical
	@$(MAKE) argocd-pw

init-infisical: ## Bootstrapt Infisical (Admin, Projekt, Keys & K8s Machine Identity)
	@echo "5. Warte bis ArgoCD Infisical erstellt hat..."
	@until [ -n "$$(kubectl get deployment -n $(INFISICAL_NS) -o name 2>/dev/null)" ]; do \
		sleep 3; \
	done
	@echo "    Warte bis Infisical Deployments bereit sind..."
	@kubectl wait --for=condition=available --timeout=600s deployment --all -n $(INFISICAL_NS)
	@echo "    Warte auf Infisical API ($(INFISICAL_URL))..."
	@until curl -sf $(INFISICAL_URL)/api/status >/dev/null; do sleep 3; done

	@ALREADY_SETUP=$$(curl -s $(INFISICAL_URL)/api/status | jq -r '.hasUsers'); \
	if [ "$$ALREADY_SETUP" = "true" ]; then \
		echo "    Infisical ist bereits eingerichtet – überspringe Bootstrap."; \
		exit 0; \
	fi

	@echo "6. Erstelle Admin-User & Organisation in Infisical..."
	@BOOTSTRAP_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/admin/bootstrap" \
		-H "Content-Type: application/json" \
		-d '{ \
			"email": "$(INFISICAL_ADMIN_EMAIL)", \
			"password": "$(INFISICAL_ADMIN_PASSWORD)", \
			"organization": "$(INFISICAL_ORG_NAME)" \
		}'); \
	TOKEN=$$(echo "$$BOOTSTRAP_RES" | jq -r '.identity.credentials.token'); \
	ORG_ID=$$(echo "$$BOOTSTRAP_RES" | jq -r '.organization.id'); \
	\
	echo "7. Erstelle Projekt '$(INFISICAL_PROJECT_NAME)'..."; \
	PROJ_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/projects" \
		-H "Authorization: Bearer $$TOKEN" \
		-H "Content-Type: application/json" \
		-d "{\"projectName\": \"$(INFISICAL_PROJECT_NAME)\", \"slug\": \"$(INFISICAL_PROJECT_NAME)\", \"type\": \"secret-manager\"}"); \
	PROJ_ID=$$(echo "$$PROJ_RES" | jq -r '.project.id'); \
	\
	echo "8. Lege initiale Keys (Secrets) an..."; \
	LITELLM_KEY="sk-$$(openssl rand -hex 16)"; \
	for SECRET in \
		"MODAL_TOKEN_ID=$${MODAL_TOKEN_ID:-placeholder-id}" \
		"MODAL_TOKEN_SECRET=$${MODAL_TOKEN_SECRET:-placeholder-secret}" \
		"MODAL_VLLM_ENDPOINT=$${MODAL_VLLM_ENDPOINT:-http://modal.run}"; do \
		KEY="$${SECRET%%=*}"; \
		VAL="$${SECRET#*=}"; \
		curl -sf -X POST "$(INFISICAL_URL)/api/v3/secrets/raw/$$KEY" \
			-H "Authorization: Bearer $$TOKEN" \
			-H "Content-Type: application/json" \
			-d "{\"workspaceId\": \"$$PROJ_ID\", \"environment\": \"dev\", \"secretValue\": \"$$VAL\", \"type\": \"shared\"}" >/dev/null; \
	done; \
	\
	echo "9. Erstelle Machine Identity (Universal Auth) für K8s Operator..."; \
	ID_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/identities" \
		-H "Authorization: Bearer $$TOKEN" \
		-H "Content-Type: application/json" \
		-d "{\"name\": \"k8s-operator\", \"organizationId\": \"$$ORG_ID\", \"role\": \"admin\"}"); \
	IDENTITY_ID=$$(echo "$$ID_RES" | jq -r '.identity.id'); \
	\
	AUTH_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/auth/universal-auth/identities/$$IDENTITY_ID" \
		-H "Authorization: Bearer $$TOKEN" \
		-H "Content-Type: application/json" \
		-d '{}'); \
	CLIENT_ID=$$(echo "$$AUTH_RES" | jq -r '.identityUniversalAuth.clientId'); \
	\
	SECRET_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/auth/universal-auth/identities/$$IDENTITY_ID/client-secrets" \
		-H "Authorization: Bearer $$TOKEN" \
		-H "Content-Type: application/json" \
		-d '{"description": "k3d-local"}'); \
	CLIENT_SECRET=$$(echo "$$SECRET_RES" | jq -r '.clientSecret'); \
	\
	curl -sf -X POST "$(INFISICAL_URL)/api/v1/workspace/$$PROJ_ID/memberships/identities/$$IDENTITY_ID" \
		-H "Authorization: Bearer $$TOKEN" \
		-H "Content-Type: application/json" \
		-d '{"role": "admin"}' >/dev/null; \
	\
	kubectl create secret generic infisical-universal-auth \
		-n $(INFISICAL_NS) \
		--from-literal=clientId="$$CLIENT_ID" \
		--from-literal=clientSecret="$$CLIENT_SECRET" \
		--dry-run=client -o yaml | kubectl apply -f -; \
	\
	echo "--> Infisical bereit! Login: $(INFISICAL_ADMIN_EMAIL) / $(INFISICAL_ADMIN_PASSWORD)"

argocd-pw: ## Gibt das initiale ArgoCD Admin-Passwort aus
	@echo "\nArgoCD Admin Passwort:"
	@kubectl -n $(ARGOCD_NS) get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo "\n"

