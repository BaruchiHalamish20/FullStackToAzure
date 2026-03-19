# Azure Container Apps – External PostgreSQL Demo

This demo exposes PostgreSQL over **external TCP** so you can connect from your laptop.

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
   +--> postgres-service (external TCP :5432)
         (NSG: your IP only)
```

## Deploy

```bash
bash bash/deploy-external-postgress-only.sh
```

The script is **idempotent** — safe to re-run. On re-run it reuses existing ACR, skips existing resources, and updates container apps in place.

## Why a VNet is required

Azure Container Apps requires a **custom VNet environment** for external TCP ingress.

Without it you get:

```
ContainerAppTcpRequiresVnet
```

## Connection paths

| From | Host | Port |
|------|------|------|
| Frontend (nginx proxy) | `api-service` internal FQDN | 80 |
| API service | `postgres-service` | 5432 |
| Your laptop | `<postgres-fqdn>` | 5432 |

## Connect from laptop

```bash
psql -h <postgres-fqdn> -U postgres -d demo
```

Or use: pgAdmin, DBeaver, DataGrip.

## Test from the frontend

Open the frontend URL in your browser. The dashboard has buttons for Health Check, Init Database, and Get Products (displayed as a table with record count).

## Test from CLI

```bash
# Via frontend proxy:
curl --ssl-no-revoke https://<frontend-fqdn>/api/health
curl --ssl-no-revoke https://<frontend-fqdn>/api/init
curl --ssl-no-revoke https://<frontend-fqdn>/api/products
```

## Scale-to-zero

Frontend is configured with `--min-replicas 0`. API stays at `--min-replicas 1` (avoids cold start timeouts from nginx proxy). PostgreSQL stays at `--min-replicas 1`.

## State file

After deployment, connection details are saved to `bash/state/deploy-external-postgress-only.state`.

## Cost considerations

Idle cost comes mainly from:

- PostgreSQL container (min replicas = 1)
- API container (min replicas = 1)
- Azure Container Registry
- Log Analytics

Frontend can scale to zero.

## Cleanup

```bash
az group delete --name aca-external-rg --yes
```
