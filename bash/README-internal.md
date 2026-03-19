# Azure Container Apps – Internal Services Demo

## Architecture

```
Internet
   |
   +--> frontend-service (external HTTP :3000)
   |         |
   |         +-- /          serves React dashboard
   |         +-- /api/*     nginx proxy --> api-service (internal HTTP)
   |
   |    api-service (internal HTTP :5000)
   |         |
   |         v  DB_HOST=postgres-service
   |    postgres-service (internal TCP :5432)
   |
   +--> pgadmin-service (external HTTP)
   |
   +--> adminer-service (external HTTP)
```

**Key concepts:**
- `DB_HOST=postgres-service` — ACA service discovery by app name (like Docker Compose)
- **Frontend** (React + nginx) is the only external service — proxies `/api/*` to the internal API
- **API** is internal — not reachable from the internet, only from within the ACA environment
- **PostgreSQL** is internal TCP — only reachable by other containers in the environment
- nginx uses `proxy_http_version 1.1` (ACA's Envoy proxy requires HTTP/1.1, rejects 1.0 with 426)
- api-service has `allowInsecure: true` so nginx can proxy over HTTP (no TLS verification needed)

## Deploy

```bash
bash bash/deploy-internal-postgress.sh
```

The script is **idempotent** — safe to re-run. On re-run it reuses existing ACR, skips existing resources, and updates container apps in place.

## Steps

1. Create resource group
2. Create Azure Container Registry (or reuse existing)
3. Build container images in ACR (API + Frontend)
4. Create ACA environment
5. Deploy PostgreSQL (internal TCP)
6. Deploy Python API (internal HTTP, min-replicas 1)
7. Enable `allowInsecure` on API ingress (for nginx HTTP proxy)
8. Deploy React Frontend (external HTTP, passes `API_FQDN` env var)
9. Deploy pgAdmin (external HTTP)
10. Deploy Adminer (external HTTP)
11. Test API connectivity

## How the nginx reverse proxy works

The frontend container runs nginx which:
1. Serves the React SPA on port 3000
2. Proxies `/api/*` requests to the internal API service

nginx resolves the API using the `API_FQDN` environment variable (set by the deploy script to the full internal FQDN, e.g. `api-service.internal.xxx.northeurope.azurecontainerapps.io`).

```nginx
location /api/ {
    proxy_pass http://${API_FQDN}/;
    proxy_http_version 1.1;
}
```

## Test from the frontend

Open the frontend URL in your browser. The dashboard has buttons for:
- **Health Check** — calls `/api/health`
- **Init Database** — calls `/api/init` (creates products table)
- **Get Products** — calls `/api/products` (displays as a table with record count)

## Test from CLI

```bash
# Via frontend proxy:
curl --ssl-no-revoke https://<frontend-fqdn>/api/health
curl --ssl-no-revoke https://<frontend-fqdn>/api/init
curl --ssl-no-revoke https://<frontend-fqdn>/api/products
```

## Scale-to-zero

Frontend, pgAdmin, and Adminer are configured with `--min-replicas 0`. After inactivity, ACA scales them down.

API is configured with `--min-replicas 1` (always running, avoids cold start timeouts from nginx proxy).

PostgreSQL stays at `--min-replicas 1` (always running).

## State file

After deployment, connection details are saved to `bash/state/deploy-internal-postgress.state`.

## Cleanup

```bash
az group delete --name aca-demo-internal-rg --yes
```
