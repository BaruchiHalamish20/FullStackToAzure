# Azure Container Apps — Internal & External Ingress Patterns

Deploy a real full-stack application to Azure — from a single bash script to enterprise-grade Terraform — in a 6-part series.

## LinkedIn Series — Full-Stack to Azure

| Part | Title | What's Covered | Key Files |
|---|---|---|---|
| **1** | Service Discovery (No Kubernetes) | Internal/external ingress, TCP, name-based discovery | `bash/deploy-internal-postgress.sh` |
| **2** | Exposing PostgreSQL with VNet + NSG | External TCP, network isolation, laptop access | `bash/deploy-external-postgress-only.sh` |
| **3** | Key Vault, WAF & Managed Identity | Secrets out of scripts, API key auth, App Gateway | `bash/deploy-external-secure.sh` |
| **4** | Infrastructure as Code — Terraform & Bicep | Same patterns, codified | `terraform/poc/`, `bicep/` |
| **5** | Enterprise Multi-Cloud Terraform | Hierarchical config, stacks, modules, Terragrunt | `terraform/deployments/`, `terraform/stacks/` |
| **6** | CI/CD with GitHub Actions | Automated build, deploy, environment promotion | `.github/workflows/` |

## Architecture

```
Internet ──> frontend-service (React + nginx, external :3000)
                  ├── /         → serves React dashboard
                  └── /api/*    → proxy to api-service (internal :5000)
                                        |
                                        v
                                  postgres-service (:5432)
```

## Project Structure

```
services/
  backend/           — Flask API (app.py, Dockerfile, requirements.txt)
  frontend/          — React dashboard (Vite, nginx reverse proxy, Dockerfile)
bash/                — Shell deploy scripts (4 patterns)
bicep/               — Bicep IaC (3 patterns + shared modules)
terraform/
  modules/azure/     — Reusable Azure modules (networking, registry, container-app, etc.)
  stacks/            — Compositions (platform stack, workload stack)
  deployments/       — Enterprise hierarchical multi-cloud (Terragrunt + vanilla TF)
  poc/               — Classroom POC patterns (internal, external, external-secure)
docs/                — Shared documentation
```

## Deployment Patterns

| Pattern | Bash | Bicep | Terraform |
|---|---|---|---|
| **Internal** — postgres internal, pgAdmin, Adminer | `bash/` | `bicep/internal/` | `terraform/poc/internal/` |
| **External** — postgres external TCP, VNet + NSG | `bash/` | `bicep/external/` | `terraform/poc/external/` |
| **External Secure** — Key Vault, WAF, API key auth | `bash/` | `bicep/external-secure/` | `terraform/poc/external-secure/` |
| **Internal Secure** — Key Vault, WAF, pgAdmin, Adminer | `bash/` | — | — |

## Quick Start

```bash
# Pick a pattern and run from the project root:
bash bash/deploy-internal-postgress.sh
bash bash/deploy-external-postgress-only.sh
bash bash/deploy-external-secure.sh
bash bash/deploy-internal-secure.sh

# Or use Bicep / Terraform:
bash bicep/internal/deploy.sh
bash terraform/poc/internal/deploy.sh
```

## Enterprise Terraform (Hierarchical Config)

Two-stack architecture with config inheritance: `base → cloud → environment → customer`

```bash
# Option 1: Vanilla TF (-var-file stacking)
cd terraform/deployments/azure/prod && bash deploy.sh      # Platform
cd terraform/deployments/azure/outpost && bash deploy.sh   # Workloads

# Option 2: Terragrunt
cd terraform/deployments/azure && terragrunt run-all apply
```

Multi-cloud scaffolding: `deployments/{aws,gcp,oci}/`

See [terraform/README.md](terraform/) for full details.

## Documentation

- [Shared docs](docs/) — architecture, troubleshooting, importing images
- [Bash scripts](bash/) — pattern-specific READMEs and demo guides
- [Bicep](bicep/) — modules and deployment guide
- [Terraform](terraform/) — modules, stacks, deployments, and enterprise guide
