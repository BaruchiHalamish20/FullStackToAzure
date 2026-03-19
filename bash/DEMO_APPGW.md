# Application Gateway Demo

## Why Application Gateway?

Azure Container Apps gives you an FQDN per service, but in production you need more:

| Concern | ACA alone | ACA + App Gateway |
|---|---|---|
| **WAF protection** | None — app handles its own security | OWASP rule sets block SQL injection, XSS, etc. before traffic reaches your app |
| **Single entry point** | Each service has its own FQDN | One static public IP for all backend services |
| **Layer 7 routing** | Basic ingress only | Path-based and host-based routing, URL rewrites, header manipulation |
| **Health probes** | ACA restarts unhealthy containers | App Gateway stops sending traffic to unhealthy backends — no 500s to users |
| **SSL termination** | ACA handles its own TLS | Centralized certificate management, offload TLS from backends |
| **Load balancing** | ACA distributes across replicas internally | App Gateway distributes across multiple ACA apps or revisions |

**Bottom line:** App Gateway is the front door. ACA runs your containers. Together they give you enterprise-grade ingress with WAF, monitoring, and a stable IP.

---

## Layer 7 Load Balancing — Show Multiple Replicas

### Step 1 — Scale up to 3 replicas

```bash
az containerapp update --name api-service --resource-group aca-secure-rg-northeurope --min-replicas 3 --max-replicas 4
```

Verify replicas in the portal: **api-service** > **Revisions and replicas** > click active revision.

### Step 2 — Hit App Gateway repeatedly, observe different hostnames

```bash
for i in {1..10}; do curl -s -H "X-API-Key: 381fd0ce693ed017c1030f1a786e19aeaa2ad95fa63416f6f838c827ef08a74a" http://20.123.26.25/health; echo; done
```

Expected output — each request may land on a different replica:

```json
{"hostname":"api-service--abc-1","status":"ok"}
{"hostname":"api-service--abc-2","status":"ok"}
{"hostname":"api-service--abc-3","status":"ok"}
```

### Step 3 — Scale down to 1 replica

```bash
az containerapp update --name api-service --resource-group aca-secure-rg-northeurope --min-replicas 0 --max-replicas 1
```

### Step 4 — Hit App Gateway again, observe single hostname

```bash
for i in {1..6}; do curl -s -H "X-API-Key: 381fd0ce693ed017c1030f1a786e19aeaa2ad95fa63416f6f838c827ef08a74a" http://20.123.26.25/health; echo; done
```

Expected output — all requests land on the same replica:

```json
{"hostname":"api-service--xyz-1","status":"ok"}
{"hostname":"api-service--xyz-1","status":"ok"}
{"hostname":"api-service--xyz-1","status":"ok"}
```

---

## Monitoring — WAF Logs

### Prerequisites

Diagnostic settings must be configured to send logs to a Log Analytics workspace.

**Setup (one-time):**

1. Portal: **aca-appgw** > **Diagnostic settings** > **Add diagnostic setting**
2. Name: `waf-logs`
3. Check **ApplicationGatewayFirewallLog** and **ApplicationGatewayAccessLog**
4. Check **Send to Log Analytics workspace** > select `workspace-acasecurergnortheurope78uW`
5. Save

Logs take ~5 minutes to start flowing after enabling.

### Viewing Logs

**Important:** Query from the **Log Analytics workspace**, not from the App Gateway Logs blade.

1. Portal: search **Log Analytics workspaces** > open `workspace-acasecurergnortheurope78uW`
2. Click **Logs** in the left menu

### Demo — Trigger WAF block and view it

**Step 1 — Send a SQL injection attempt:**

```bash
curl "http://20.123.26.25/products?id=1'%20OR%201=1--"
```

Expected: `403 Forbidden` — WAF blocked the request.

**Step 2 — View the blocked request in logs (wait ~5 min):**

```
AzureDiagnostics
| where Category == "ApplicationGatewayFirewallLog"
| take 10
```

**Step 3 — Filter for blocked requests only:**

```
AzureDiagnostics
| where Category == "ApplicationGatewayFirewallLog"
| where action_s == "Blocked" or action_s == "Matched"
| project TimeGenerated, ruleId_s, message_s, requestUri_s, clientIp_s, action_s
| order by TimeGenerated desc
```

> If `action_s` column doesn't exist, first discover available columns:
> ```
> AzureDiagnostics
> | where Category == "ApplicationGatewayFirewallLog"
> | take 1
> ```
> Then adjust the query to use the actual column names.

**Step 4 — View all access logs (healthy + blocked):**

```
AzureDiagnostics
| where Category == "ApplicationGatewayAccessLog"
| project TimeGenerated, httpStatus_d, requestUri_s, clientIP_s, host_s
| order by TimeGenerated desc
| take 20
```

---

## Alerts — Block Traffic from Specific IP Range

Create an alert that fires when requests come from the `46.116.0.0/16` range.

### Step 1 — Create the alert rule via Portal

1. Go to **Log Analytics workspace** `workspace-acasecurergnortheurope78uW`
2. Click **Logs**, run this query to verify it works:

```
AzureDiagnostics
| where Category == "ApplicationGatewayAccessLog"
| where clientIP_s startswith "46.116."
| project TimeGenerated, clientIP_s, requestUri_s, httpStatus_d
```

3. Click **+ New alert rule** (top bar)
4. **Condition** tab:
   - **Measurement**: Table rows > **Greater than** > `0`
   - **Evaluation**: Run every **5 minutes**, lookback **5 minutes**
5. **Actions** tab:
   - Click **Create action group**
   - Name: `notify-suspicious-ip`
   - **Notifications**: Email/SMS > enter your email
   - Save
6. **Details** tab:
   - Alert rule name: `Traffic from 46.116.0.0/16`
   - Severity: **2 - Warning**
   - Resource group: `aca-secure-rg-northeurope`
7. Click **Review + Create**

### Step 2 — Trigger the alert

From your machine (which is on 46.116.x.x):

```bash
for i in {1..5}; do curl -s http://20.123.26.25/health; echo; done
```

### Step 3 — View fired alerts

**Option A — Portal:**

1. Search **Monitor** in the portal
2. Click **Alerts** in the left menu
3. Filter by resource group `aca-secure-rg-northeurope`
4. You should see the alert with severity **Warning** after ~5-10 minutes

**Option B — CLI:**

```bash
az monitor alert list --resource-group aca-secure-rg-northeurope -o table
```

**Option C — Log Analytics query:**

```
AlertsManagementResources
| where properties.essentials.severity == "Sev2"
| project name, properties.essentials.startDateTime, properties.essentials.monitorCondition
| order by properties.essentials.startDateTime desc
```

### Step 4 — Check email

You should receive an email notification from Azure Monitor with alert details including the client IP and request URI.

---

## Cleanup

```bash
# Scale back to normal
az containerapp update --name api-service --resource-group aca-secure-rg-northeurope --min-replicas 0 --max-replicas 5

# Delete everything
az group delete --name aca-secure-rg-northeurope --yes
```
