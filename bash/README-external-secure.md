# Azure Container Apps – Secured External Deployment

Production-style security layers on top of the external ACA pattern. For practical-azure classroom demos — teaching real-world security.

## Architecture

```
Internet
   |
   +--> Application Gateway v2 + WAF (HTTP :80)
   |         |
   |         v  (HTTPS backend)
   +--> frontend-service (external HTTP :3000)
   |         |
   |         +-- /          serves React dashboard
   |         +-- /api/*     nginx proxy --> api-service (internal HTTP)
   |
   |    api-service (internal HTTP :5000)
   |         |  X-API-Key required
   |         v  DB_HOST=postgres-service
   +--> postgres-service (external TCP :5432)
         (NSG: your IP only)

Key Vault --(managed identity)--> secrets: DB_USER, DB_PASSWORD, API_KEY
```

## Security layers

| Layer | What | Why |
|-------|------|-----|
| **Key Vault** | DB credentials + API key stored as secrets | No hardcoded passwords in container env vars |
| **Managed Identity** | User-assigned identity reads secrets via RBAC | No credential passing between services |
| **API Key Auth** | `X-API-Key` header on all endpoints except `/health` and `/ready` | Protect API from unauthorized access |
| **Internal API** | api-service uses internal ingress, only reachable via frontend nginx proxy | Reduced attack surface |
| **App Gateway + WAF** | OWASP 3.2 rule set, Prevention mode | SQL injection, XSS, and other OWASP top-10 protection |
| **NSG** | PostgreSQL TCP restricted to your IP | No open DB port to the internet |

## Deploy

```bash
bash deploy-external-secure.sh
```

The script is **idempotent** — safe to re-run. On re-run it reuses existing ACR, Key Vault, managed identity, and updates container apps in place.

Provisioning takes ~15-20 minutes (App Gateway alone is 5-10 min).

## Steps

| Step | Resource | Notes |
|------|----------|-------|
| 0 | Pre-flight | Extensions, IP detection |
| 1 | Resource group | Idempotent |
| 2 | ACR + image build | Reuses existing ACR |
| 3 | VNet + NSG + subnets | ACA subnet + AppGW subnet |
| 4 | Key Vault + secrets | RBAC-enabled, stores db-user, db-password, api-key |
| 5 | Managed identity | Key Vault Secrets User role |
| 6 | ACA environment | Custom VNet |
| 7 | PostgreSQL | External TCP, SSL, Key Vault secrets |
| 8 | API service | SSL, API key, Key Vault secrets |
| 9 | App Gateway + WAF | OWASP 3.2, Prevention mode |
| 10 | Endpoints + tests | Prints all connection details |

## Test from the frontend

Open the frontend URL in your browser. The dashboard has buttons for Health Check, Init Database, and Get Products (displayed as a table with record count). Enter the API key in the input field for authenticated endpoints.

## Test from CLI

```bash
# Via frontend proxy:
curl --ssl-no-revoke https://<frontend-fqdn>/api/health
curl --ssl-no-revoke -H "X-API-Key: <your-api-key>" https://<frontend-fqdn>/api/products
curl --ssl-no-revoke -H "X-API-Key: <your-api-key>" https://<frontend-fqdn>/api/init

# Via App Gateway:
curl http://<appgw-ip>/health
curl -H "X-API-Key: <your-api-key>" http://<appgw-ip>/products
```

## Connect to PostgreSQL from laptop

```bash
psql "host=<postgres-fqdn> port=5432 dbname=demo user=postgres sslmode=require"
```

Password is stored in Key Vault — retrieve it from the state file or Key Vault:

```bash
az keyvault secret show --vault-name <kv-name> --name db-password --query value -o tsv
```

## State file

After deployment, all connection details (URLs, API key, credentials) are saved to `state/deploy-external-secure.state`.

## Scale-to-zero

Frontend is configured with `--min-replicas 0`. API stays at `--min-replicas 1` (avoids cold start timeouts from nginx proxy). PostgreSQL stays at `--min-replicas 1`.

## Cost considerations

This is the most expensive demo pattern due to:

- **Application Gateway v2 WAF** — fixed hourly cost (~$0.36/hr)
- **Key Vault** — minimal cost (secrets operations)
- PostgreSQL container (min replicas = 1)
- Azure Container Registry
- Log Analytics

Tear down promptly after demos.

## How routing works when API scales to multiple replicas

```
App Gateway ──HTTPS──> ACA FQDN (api-service.xxx.azurecontainerapps.io)
                            |
                      ACA Envoy proxy (built-in)
                       /    |    \
                      v     v     v
                   pod-1  pod-2  pod-3  pod-4
```

App Gateway does **not** route to individual containers. It has a single backend: the ACA FQDN. ACA's built-in **Envoy proxy** handles the load balancing across all replicas internally.

- App Gateway resolves the ACA FQDN → ACA's ingress IP
- ACA's Envoy proxy distributes traffic across all running replicas (round-robin)
- Health probes from App Gateway hit `/health` on the FQDN — Envoy routes the probe to a healthy replica
- When ACA scales from 1→4, Envoy automatically picks up the new pods — App Gateway config doesn't change

This means App Gateway is a **WAF + TLS termination layer**, not a container-aware load balancer. All replica-level load balancing is ACA's job.

## Application Gateway v2 vs Azure Front Door

This demo uses **Application Gateway v2** because it's simpler to set up in a VNet and good for classroom demos. For production, consider **Azure Front Door**.

| | App Gateway v2 | Azure Front Door |
|--|----------------|------------------|
| **Scope** | Regional (single VNet) | Global (anycast, edge PoPs worldwide) |
| **WAF** | OWASP 3.2, regional | OWASP 3.2 + bot protection, at the edge |
| **TLS** | You manage certs or use Key Vault | Free managed TLS certs, auto-renewal |
| **Routing** | Path-based, single region | Path + header + geo routing, multi-region failover |
| **CDN** | No | Built-in (static content caching at edge) |
| **Backend** | IP/FQDN in same VNet or public | Any public endpoint (ACA FQDN, App Service, etc.) |
| **Private backend** | Yes (via VNet) | Yes (via Private Link) |
| **Provisioning** | 5-10 min, requires dedicated /27 subnet | ~2 min, no subnet needed |
| **Cost** | Fixed hourly (~$0.36/hr) + capacity units | Per-request pricing, no idle cost |
| **Best for** | Single-region, VNet-integrated apps | Multi-region, global apps, zero-idle-cost |

### When to use Front Door instead

- **Multi-region** — active-active or failover across regions
- **Global users** — edge PoPs reduce latency worldwide
- **No VNet requirement** — Front Door connects to any public FQDN (ACA is already public)
- **Cost-sensitive** — pay per request, no fixed hourly cost for idle demos
- **Auto TLS** — free managed certificates with custom domains

### When App Gateway is the right choice

- **VNet-integrated backends** — need private connectivity within the VNet
- **Regulatory** — traffic must stay in-region, no edge routing
- **Existing VNet topology** — App Gateway fits into hub-spoke network designs
- **URL rewrite / redirect** — advanced L7 rules within the VNet

### Front Door equivalent setup

```bash
# Instead of App Gateway, you would:
az afd profile create --profile-name aca-fd --resource-group $RG --sku Premium_AzureFrontDoor
az afd endpoint create --endpoint-name api --profile-name aca-fd --resource-group $RG
az afd origin-group create --origin-group-name api-backends --profile-name aca-fd --resource-group $RG \
  --probe-path "/health" --probe-protocol Https --probe-interval-in-seconds 30
az afd origin create --origin-group-name api-backends --profile-name aca-fd --resource-group $RG \
  --origin-name aca-api --host-name "<api-fqdn>" --origin-host-header "<api-fqdn>" \
  --http-port 80 --https-port 443 --priority 1
az afd route create --endpoint-name api --profile-name aca-fd --resource-group $RG \
  --route-name default --origin-group api-backends --https-redirect Enabled \
  --supported-protocols Http Https
az afd security-policy create --profile-name aca-fd --resource-group $RG \
  --security-policy-name waf --domains "<endpoint-id>" --waf-policy "<waf-policy-id>"
```

## Classroom talking points

1. **Key Vault vs env vars** — show the Azure Portal Key Vault secrets vs the `secretref:` in container app config
2. **Managed identity** — no passwords in deploy scripts, RBAC-based access
3. **WAF in action** — try `curl "http://<appgw-ip>/products?id=1 OR 1=1"` to see WAF block SQL injection
4. **SSL verification** — connect with `sslmode=require` vs `sslmode=disable` to show the difference
5. **API key auth** — show 401 without key, 200 with key, `/health` exempt for probes

## Cleanup

```bash
az group delete --name aca-secure-rg --yes
```
