# Importing Public Images to ACR

When deploying container apps that use public Docker Hub images (postgres, adminer, pgAdmin), you may hit **Docker Hub rate limits** (`ImagePullBackOff`, `toomanyrequests`). The fix is to import these images into your own ACR.

---

## The Problem

```
1/1 Pending: ImagePullBackOff on legion
```

Docker Hub limits anonymous pulls to **100 per 6 hours** per IP. ACR build tasks share IPs, so you can exhaust this quickly.

---

## Option 1: Import Images to ACR (Recommended)

Import once, pull unlimited from your own registry.

```bash
# Find your ACR name
ACR_NAME=$(az acr list --resource-group <your-resource-group> --query "[0].name" -o tsv)

# Import public images into your ACR
az acr import --name "$ACR_NAME" --source docker.io/library/postgres:15 --image postgres:15
az acr import --name "$ACR_NAME" --source docker.io/library/adminer:latest --image adminer:latest
az acr import --name "$ACR_NAME" --source docker.io/dpage/pgadmin4:latest --image pgadmin4:latest
```

Then update your container apps to use the ACR images:

```bash
ACR_SERVER=$(az acr show --name "$ACR_NAME" --query loginServer -o tsv)

az containerapp update --name postgres-service -g <your-rg> --image "$ACR_SERVER/postgres:15"
az containerapp update --name adminer-service  -g <your-rg> --image "$ACR_SERVER/adminer:latest"
az containerapp update --name pgadmin-service  -g <your-rg> --image "$ACR_SERVER/pgadmin4:latest"
```

### Per Resource Group

```bash
# Bash scripts
ACR_NAME=$(az acr list -g aca-demo-internal-rg --query "[0].name" -o tsv)

# Bicep internal
ACR_NAME=$(az acr list -g aca-bicep-internal-rg-swedencentral --query "[0].name" -o tsv)

# Bicep external
ACR_NAME=$(az acr list -g aca-bicep-external-rg --query "[0].name" -o tsv)

# Terraform internal
ACR_NAME=$(az acr list -g aca-tf-internal-rg --query "[0].name" -o tsv)

# Terraform external
ACR_NAME=$(az acr list -g aca-tf-external-rg --query "[0].name" -o tsv)
```

---

## Option 2: Wait and Retry

Docker Hub rate limits reset after **6 hours**. If you're not in a hurry:

```bash
# Wait ~15 minutes, then restart the failed revision
az containerapp revision restart \
  --name adminer-service \
  --resource-group <your-rg> \
  --revision $(az containerapp revision list \
    --name adminer-service \
    --resource-group <your-rg> \
    --query "[0].name" -o tsv)
```

---

## Option 3: Docker Hub Login (Authenticated Pulls)

Authenticated users get **200 pulls per 6 hours**. Create a free Docker Hub account and add credentials:

```bash
# Create a secret with Docker Hub credentials
az containerapp secret set \
  --name adminer-service \
  --resource-group <your-rg> \
  --secrets dockerhub-pass=<your-docker-hub-password>

# Add Docker Hub as a registry
az containerapp registry set \
  --name adminer-service \
  --resource-group <your-rg> \
  --server docker.io \
  --username <your-docker-hub-username> \
  --password-name dockerhub-pass
```

---

## Full Import Script

Run this once per ACR to import all public images used in this project:

```bash
#!/usr/bin/env bash
set -euo pipefail

ACR_NAME="${1:?Usage: $0 <acr-name>}"

echo "Importing public images into ACR: $ACR_NAME"

az acr import --name "$ACR_NAME" --source docker.io/library/postgres:15        --image postgres:15       --force
az acr import --name "$ACR_NAME" --source docker.io/library/adminer:latest     --image adminer:latest    --force
az acr import --name "$ACR_NAME" --source docker.io/dpage/pgadmin4:latest      --image pgadmin4:latest   --force

ACR_SERVER=$(az acr show --name "$ACR_NAME" --query loginServer -o tsv)

echo ""
echo "Done. Use these images:"
echo "  postgres: $ACR_SERVER/postgres:15"
echo "  adminer:  $ACR_SERVER/adminer:latest"
echo "  pgadmin:  $ACR_SERVER/pgadmin4:latest"
```

Save as `import-images.sh` and run:

```bash
bash import-images.sh <your-acr-name>
```

---

## Verifying the Fix

After importing and updating, check that the container is running:

```bash
az containerapp revision list \
  --name adminer-service \
  --resource-group <your-rg> \
  --query "[].{name:name, status:properties.runningState}" \
  -o table
```

Expected output: `Running`
