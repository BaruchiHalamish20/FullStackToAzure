# Bash Deploy Scripts

Shell scripts for deploying ACA patterns. Each script is self-contained — creates resource group, ACR, builds images, provisions ACA environment, and deploys all services.

## Architecture (all patterns)

```
Internet --> frontend-service (React + nginx, external :3000)
                  |
                  +-- /          serves React dashboard
                  +-- /api/*     nginx proxy --> api-service (internal)
                                                     |
                                                     v
                                               postgres-service (:5432)
```

The frontend is always the only internet-facing app service. The API is internal — reachable only within the ACA environment via nginx reverse proxy (`proxy_http_version 1.1`, `allowInsecure` for HTTP).

## Scripts

| Script | Pattern | Services |
|---|---|---|
| `deploy-internal-postgress.sh` | Internal | frontend (ext), api (int), postgres (int TCP), pgAdmin, Adminer |
| `deploy-external-postgress-only.sh` | External | frontend (ext), api (int), postgres (ext TCP), VNet + NSG |
| `deploy-internal-secure.sh` | Internal Secure | frontend (ext), api (int), postgres (int), Key Vault, WAF, pgAdmin, Adminer |
| `deploy-external-secure.sh` | External Secure | frontend (ext), api (int), postgres (ext TCP), Key Vault, WAF, VNet + NSG |

## Usage

Run from the project root:

```bash
# Internal — recommended for first demo
bash bash/deploy-internal-postgress.sh

# External — exposes PostgreSQL for laptop access
bash bash/deploy-external-postgress-only.sh

# Internal Secure — Key Vault + WAF + pgAdmin + Adminer
bash bash/deploy-internal-secure.sh

# External Secure — Key Vault + WAF + VNet + NSG
LOCATION=northeurope bash bash/deploy-external-secure.sh
```

## How the frontend works

Each script:
1. Deploys api-service with `--ingress internal`
2. Enables `allowInsecure` on the API ingress (so nginx can proxy over HTTP)
3. Queries the API's internal FQDN
4. Passes it as `API_FQDN` env var to the frontend container
5. nginx inside the frontend uses `API_FQDN` to proxy `/api/*` requests

## State Files

Scripts save deployment state to `bash/state/`. On reruns, state is loaded to reuse Key Vault names, secrets, and ACR names.

## Pattern Details

- [Internal pattern](README-internal.md) — service discovery, internal ingress, pgAdmin, Adminer
- [External pattern](README-external.md) — external TCP PostgreSQL, VNet + NSG, laptop access
- [External Secure pattern](README-external-secure.md) — Key Vault, managed identity, API key auth, App Gateway + WAF
- [Application Gateway demo guide](DEMO_APPGW.md) — load balancing, WAF, monitoring, alerts

## Cleanup

```bash
az group delete --name aca-demo-internal-rg --yes
az group delete --name aca-external-rg --yes
az group delete --name aca-int-secure-rg-northeurope --yes
az group delete --name aca-secure-rg-northeurope --yes

rm -f bash/state/deploy-internal-postgress.state
rm -f bash/state/deploy-internal-secure.state
rm -f bash/state/deploy-external-postgress-only.state
rm -f bash/state/deploy-internal-secure.sh

```
