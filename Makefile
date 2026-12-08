-include .env
export

CLUSTER_NAME := llmops-cluster
K3D_CONFIG := infrastructure/k3d/k3d-config.yaml
ARGOCD_NS := argocd
INFISICAL_NS := infisical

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
	@set -e; \
	BOOT_RES=$$(curl -s -X POST "$(INFISICAL_URL)/api/v1/admin/bootstrap" \
		-H "Content-Type: application/json" \
		-d '{"email":"$(INFISICAL_ADMIN_EMAIL)","password":"$(INFISICAL_ADMIN_PASSWORD)","organization":"$(INFISICAL_ORG_NAME)"}'); \
	LOGIN_RES=$$(curl -s -X POST "$(INFISICAL_URL)/api/v3/auth/login" \
		-H "Content-Type: application/json" \
		-d '{"email":"$(INFISICAL_ADMIN_EMAIL)","password":"$(INFISICAL_ADMIN_PASSWORD)"}'); \
	RAW_TOKEN=$$(echo "$$LOGIN_RES" | jq -r '.accessToken // empty'); \
	if [ -z "$$RAW_TOKEN" ]; then \
		echo "❌ Login fehlgeschlagen! BOOT_RES=$$BOOT_RES | LOGIN_RES=$$LOGIN_RES"; exit 1; \
	fi; \
	ORG_ID=$$(curl -sf "$(INFISICAL_URL)/api/v1/organization" \
		-H "Authorization: Bearer $$RAW_TOKEN" | jq -r '.organizations[0].id'); \
	ORG_TOKEN=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v3/auth/select-organization" \
		-H "Authorization: Bearer $$RAW_TOKEN" \
		-H "Content-Type: application/json" \
		-d "{\"organizationId\":\"$$ORG_ID\"}" | jq -r '.token'); \
	\
	echo "7. Erstelle Projekt '$(INFISICAL_PROJECT_NAME)'..."; \
	PROJ_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/projects" \
		-H "Authorization: Bearer $$ORG_TOKEN" \
		-H "Content-Type: application/json" \
		-d '{"projectName":"$(INFISICAL_PROJECT_NAME)","slug":"$(INFISICAL_PROJECT_NAME)","type":"secret-manager"}'); \
	PROJ_ID=$$(echo "$$PROJ_RES" | jq -r '.project.id'); \
	\
	echo "8. Lege initiale Keys (Secrets) an..."; \
	LITELLM_KEY="$${LITELLM_MASTER_KEY:-sk-$$(openssl rand -hex 16)}"; \
	for SECRET in \
		"LITELLM_MASTER_KEY=$$LITELLM_KEY" \
		"MODAL_API_KEY=$${MODAL_API_KEY:-placeholder-vllm-key}" \
		"MODAL_TOKEN_ID=$${MODAL_TOKEN_ID:-placeholder-id}" \
		"MODAL_TOKEN_SECRET=$${MODAL_TOKEN_SECRET:-placeholder-secret}" \
		"MODAL_VLLM_ENDPOINT=$${MODAL_VLLM_ENDPOINT:-http://modal.run}"; do \
		KEY="$${SECRET%%=*}"; \
		VAL="$${SECRET#*=}"; \
		curl -sf -X POST "$(INFISICAL_URL)/api/v3/secrets/raw/$$KEY" \
			-H "Authorization: Bearer $$ORG_TOKEN" \
			-H "Content-Type: application/json" \
			-d "{\"workspaceId\":\"$$PROJ_ID\",\"environment\":\"dev\",\"secretValue\":\"$$VAL\",\"type\":\"shared\"}" >/dev/null; \
	done; \
	\
	echo "9. Erstelle Machine Identity (Universal Auth) für K8s Operator..."; \
	ID_RES=$$(curl -s -X POST "$(INFISICAL_URL)/api/v1/identities" \
		-H "Authorization: Bearer $$ORG_TOKEN" \
		-H "Content-Type: application/json" \
		-d "{\"name\":\"k8s-operator\",\"organizationId\":\"$$ORG_ID\",\"role\":\"admin\"}"); \
	IDENTITY_ID=$$(echo "$$ID_RES" | jq -r '.identity.id // empty'); \
	if [ -z "$$IDENTITY_ID" ]; then \
		IDENTITY_ID=$$(curl -sf "$(INFISICAL_URL)/api/v2/organizations/$$ORG_ID/identity-memberships" \
			-H "Authorization: Bearer $$ORG_TOKEN" | jq -r '.identityMemberships[] | select(.identity.name=="k8s-operator") | .identity.id' | head -n 1); \
	fi; \
	\
	AUTH_RES=$$(curl -s -X POST "$(INFISICAL_URL)/api/v1/auth/universal-auth/identities/$$IDENTITY_ID" \
		-H "Authorization: Bearer $$ORG_TOKEN" \
		-H "Content-Type: application/json" \
		-d '{}'); \
	CLIENT_ID=$$(echo "$$AUTH_RES" | jq -r '.identityUniversalAuth.clientId // empty'); \
	if [ -z "$$CLIENT_ID" ]; then \
		CLIENT_ID=$$(curl -sf "$(INFISICAL_URL)/api/v1/auth/universal-auth/identities/$$IDENTITY_ID" \
			-H "Authorization: Bearer $$ORG_TOKEN" | jq -r '.identityUniversalAuth.clientId'); \
	fi; \
	\
	SECRET_RES=$$(curl -sf -X POST "$(INFISICAL_URL)/api/v1/auth/universal-auth/identities/$$IDENTITY_ID/client-secrets" \
		-H "Authorization: Bearer $$ORG_TOKEN" \
		-H "Content-Type: application/json" \
		-d '{"description":"k3d-local"}'); \
	CLIENT_SECRET=$$(echo "$$SECRET_RES" | jq -r '.clientSecret'); \
	\
	if [ -z "$$CLIENT_ID" ] || [ "$$CLIENT_ID" = "null" ] || [ -z "$$CLIENT_SECRET" ] || [ "$$CLIENT_SECRET" = "null" ]; then \
		echo "❌ Fehler: CLIENT_ID oder CLIENT_SECRET ist leer! (ORG_ID=$$ORG_ID, IDENTITY_ID=$$IDENTITY_ID, ID_RES=$$ID_RES)"; exit 1; \
	fi; \
	\
	curl -sf -X POST "$(INFISICAL_URL)/api/v1/projects/$$PROJ_ID/memberships/identities/$$IDENTITY_ID" \
		-H "Authorization: Bearer $$ORG_TOKEN" \
		-H "Content-Type: application/json" \
		-d '{"role":"admin"}' >/dev/null; \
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

