# 🚀 Self-Hosted LLMOps Platform on Kubernetes (GitOps)

A production-grade, end-to-end **LLMOps reference platform** running locally on **Kubernetes (k3d)**, managed declaratively via **GitOps (ArgoCD App of Apps)**, secured with self-hosted **Infisical** secret management, and designed to route traffic through **LiteLLM** to serverless GPUs (**vLLM on Modal**) and **Open WebUI**.

---

## 🏗️ Architecture

```mermaid
graph TD
    subgraph Local_Host ["Local Machine (Port 8080)"]
        Browser["Browser / API Client"]
    end

    subgraph K3d_Cluster ["k3d Kubernetes Cluster (Traefik Ingress)"]
        Traefik["Traefik Ingress Controller"]

        subgraph GitOps_Layer ["GitOps Control Plane (Wave 0)"]
            ArgoCD["ArgoCD (App of Apps)"]
        end

        subgraph Security_Layer ["Secret Management (Wave 1)"]
            Infisical["Infisical Server (Self-Hosted)"]
            Postgres[("PostgreSQL")]
            RedisInf[("Redis")]
        end

        subgraph AI_Layer ["AI Gateway & Frontend (Planned)"]
            OpenWebUI["Open WebUI"]
            LiteLLM["LiteLLM Proxy Gateway"]
            RedisCache[("Redis Semantic Cache")]
        end
    end

    subgraph Cloud_GPU ["Serverless GPU Inference (Planned)"]
        Modal["Modal (vLLM Open-Weight LLMs)"]
    end

    Browser -->|http://argocd.localhost:8080| Traefik
    Browser -->|http://infisical.localhost:8080| Traefik

    Traefik --> ArgoCD
    Traefik --> Infisical

    ArgoCD -.->|Reconciles| Infisical
    Infisical --- Postgres
    Infisical --- RedisInf

    OpenWebUI -.-> LiteLLM
    LiteLLM -.-> RedisCache
    LiteLLM -.-> Modal
```

---

## ✨ Key Engineering Highlights

* **Declarative GitOps (`App of Apps` + Sync Waves):** Bootstrapped from a single `root-app.yaml` with ordered dependency waves (`Wave 0` Ingress → `Wave 1` Infisical Server → `Wave 2` Secrets Operator → `Wave 3` AI Workloads).
* **Self-Hosted Secret Management:** Runs a full self-hosted **Infisical** instance backed by PostgreSQL and Redis inside the cluster, configured with pinned chart revisions and idempotent bootstrap secrets.
* **Idempotent Local Bootstrapping:** Single-command cluster lifecycle (`make up`, `make bootstrap`, `make down`) with declarative `k3d-config.yaml`.
* **Clean Local Ingress Routing:** Exposes services via Traefik on `*.localhost:8080` without requiring manual port-forwarding.

---

## 📂 Repository Structure

```text
llmops-platform-gitops/
├── Makefile                          # Idempotent cluster & GitOps lifecycle commands
├── apps/
│   └── litellm/                      # LiteLLM deployment
├── bootstrap/
│   └── root-app.yaml                 # ArgoCD App of Apps entry point
├── clusters/
│   └── k3d-local/                    # ArgoCD Application manifests (ordered via Sync Waves)
│       ├── 00-argocd-ingress.yaml
│       └── 01-infisical-server.yaml
|       └── 02-infisical-operator.yaml
│       └── 03-litellm.yaml
└── infrastructure/
    ├── argocd/                       # ArgoCD Traefik Ingress
    └── k3d/
        └── k3d-config.yaml           # Declarative k3d cluster specification
```

---

## ⚡ Quickstart

### Prerequisites
* [Docker](https://docker.com)
* [k3d](https://k3d.io) (`v5.6+`)
* [kubectl](https://kubernetes.io)
* [jq](https://github.io) (for automated Infisical API bootstrapping)

### 1. Configure Environment (Optional)
Copy the example environment file to customize your initial Infisical admin credentials or pre-seed Modal/LLM API keys:
```bash
cp .env.example .env
```
*(If skipped, sensible local defaults and auto-generated keys will be used.)*

### 2. Spin up the Kubernetes Cluster
```bash
make up
```

### 3. Bootstrap ArgoCD, GitOps & Infisical
Installs ArgoCD, applies `bootstrap/root-app.yaml`, and automatically provisions the Infisical admin user, `llmops` project, initial secrets, and Kubernetes Machine Identity (`universal-auth`):
```bash
make bootstrap
```

### 4. Access the Dashboards

| Service | Local URL | Credentials |
| :--- | :--- | :--- |
| **ArgoCD UI** | `http://argocd.localhost:8080` | User: `admin` / Password via `make argocd-pw` |
| **Infisical UI** | `http://infisical.localhost:8080` | Configured in `.env` (Default: `admin@llmops.local` / `SuperSecretAdmin123!`) |
| **LiteLLM Proxy** | `http://litellm.localhost:8080` | Master Key: `LITELLM_MASTER_KEY` in Infisical (`llmops` / `dev`) |

### 5. Tear Down
```bash
make down
```

---

## 🗺️  Roadmap

- [x] **Phase 1:** Reproducible `k3d` cluster + `Makefile` automation
- [x] **Phase 2:** ArgoCD `App of Apps` with Sync Waves & Traefik Ingress
- [x] **Phase 3:** Self-hosted Infisical Server (PostgreSQL + Redis) + Automated API Bootstrapping
- [x] **Phase 4:** Infisical Kubernetes Secrets Operator (`universal-auth`)
- [ ] **Phase 5:** `InfisicalSecret` CRDs & LiteLLM Gateway *(done)*, Redis Semantic Caching & Open WebUI *(next)*
- [ ] **Phase 6:** Modal (`vLLM`) serverless GPU backend + Prometheus/Grafana observability

