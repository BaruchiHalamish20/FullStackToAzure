#!/usr/bin/env bash
set -euo pipefail

############################################################
# ACA Diagnose & Fix
# Checks all container apps in a resource group for common
# issues and offers automated fixes.
############################################################

RESOURCE_GROUP="${1:-}"

if [[ -z "$RESOURCE_GROUP" ]]; then
  echo "Usage: bash diagnose-and-fix.sh <resource-group>"
  echo ""
  echo "Examples:"
  echo "  bash diagnose-and-fix.sh aca-bicep-internal-rg-swedencentral"
  echo "  bash diagnose-and-fix.sh aca-demo-internal-rg"
  echo "  bash diagnose-and-fix.sh aca-tf-internal-rg"
  exit 1
fi

echo "============================================"
echo " ACA Diagnose & Fix"
echo " Resource Group: $RESOURCE_GROUP"
echo "============================================"
echo ""

# ──────────────────────────────────────────────
# PRE-CHECK — Verify resource group exists
# ──────────────────────────────────────────────
if ! az group show --name "$RESOURCE_GROUP" -o none 2>/dev/null; then
  echo "ERROR: Resource group '$RESOURCE_GROUP' does not exist."
  echo ""
  echo "Either it was already deleted or the name is incorrect."
  echo "List existing resource groups with:  az group list -o table"
  exit 1
fi

# ──────────────────────────────────────────────
# STEP 1 — Discover all container apps
# ──────────────────────────────────────────────
echo "STEP 1 — Discovering container apps..."
APPS=$(az containerapp list --resource-group "$RESOURCE_GROUP" --query "[].name" -o tsv 2>/dev/null | tr -d '\r')

if [[ -z "$APPS" ]]; then
  echo "  No container apps found in resource group '$RESOURCE_GROUP'."
  exit 1
fi

echo "  Found apps:"
for APP in $APPS; do
  echo "    - $APP"
done
echo ""

# ──────────────────────────────────────────────
# STEP 2 — Check revision status for each app
# ──────────────────────────────────────────────
echo "STEP 2 — Checking revision status..."
echo ""

FAILED_APPS=()

for APP in $APPS; do
  RUNNING_STATE=$(az containerapp revision list \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --query "[0].properties.runningState" -o tsv 2>/dev/null | tr -d '\r' || echo "Unknown")

  HEALTH_STATE=$(az containerapp revision list \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --query "[0].properties.healthState" -o tsv 2>/dev/null | tr -d '\r' || echo "Unknown")

  REPLICAS=$(az containerapp revision list \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --query "[0].properties.replicas" -o tsv 2>/dev/null | tr -d '\r' || echo "0")

  # Check running state first — replicas can be 0 even for running apps
  if [[ "$HEALTH_STATE" == "Healthy" ]]; then
    case "$RUNNING_STATE" in
      Running|RunningAtMaxScale)
        echo "  [OK]     $APP — $RUNNING_STATE (replicas: $REPLICAS)"
        ;;
      ScaledToZero|Inactive)
        echo "  [SCALED] $APP — Scaled to zero (will cold start on first request)"
        ;;
      Processing|Activating)
        echo "  [WAIT]   $APP — $RUNNING_STATE..."
        ;;
      *)
        echo "  [??]     $APP — Status: $RUNNING_STATE, Health: $HEALTH_STATE"
        ;;
    esac
  elif [[ "$RUNNING_STATE" == "Failed" || "$HEALTH_STATE" == "Unhealthy" || "$HEALTH_STATE" == "None" ]]; then
    echo "  [FAIL]   $APP — Status: $RUNNING_STATE, Health: $HEALTH_STATE"
    FAILED_APPS+=("$APP")
  elif [[ "$RUNNING_STATE" == "Processing" ]]; then
    echo "  [WAIT]   $APP — Provisioning..."
  else
    echo "  [??]     $APP — Status: $RUNNING_STATE, Health: $HEALTH_STATE, Replicas: $REPLICAS"
    FAILED_APPS+=("$APP")
  fi
done

echo ""

if [[ ${#FAILED_APPS[@]} -eq 0 ]]; then
  echo "All apps are healthy."
  echo ""
fi

# ──────────────────────────────────────────────
# STEP 2b — Check frontend→API proxy configuration
# ──────────────────────────────────────────────
echo "STEP 2b — Checking frontend→API proxy configuration..."
echo ""

PROXY_ISSUES=()

# Check if api-service exists and has correct config
API_EXISTS=$(echo "$APPS" | grep -c "^api-service$" || true)
FRONTEND_EXISTS=$(echo "$APPS" | grep -c "^frontend-service$" || true)

if [[ "$API_EXISTS" -gt 0 && "$FRONTEND_EXISTS" -gt 0 ]]; then

  # Check api-service allowInsecure
  ALLOW_INSECURE=$(az containerapp show \
    --name api-service \
    --resource-group "$RESOURCE_GROUP" \
    --query "properties.configuration.ingress.allowInsecure" -o tsv 2>/dev/null | tr -d '\r')

  if [[ "$ALLOW_INSECURE" != "true" ]]; then
    echo "  [WARN]  api-service: allowInsecure=$ALLOW_INSECURE (should be true for nginx HTTP proxy)"
    PROXY_ISSUES+=("allowInsecure")
  else
    echo "  [OK]    api-service: allowInsecure=true"
  fi

  # Check api-service is internal
  API_EXTERNAL=$(az containerapp show \
    --name api-service \
    --resource-group "$RESOURCE_GROUP" \
    --query "properties.configuration.ingress.external" -o tsv 2>/dev/null | tr -d '\r')

  if [[ "$API_EXTERNAL" == "true" ]]; then
    echo "  [WARN]  api-service: ingress is external (should be internal)"
  else
    echo "  [OK]    api-service: ingress is internal"
  fi

  # Check api-service min-replicas
  API_MIN_REPLICAS=$(az containerapp show \
    --name api-service \
    --resource-group "$RESOURCE_GROUP" \
    --query "properties.template.scale.minReplicas" -o tsv 2>/dev/null | tr -d '\r')

  if [[ "$API_MIN_REPLICAS" == "0" ]]; then
    echo "  [WARN]  api-service: min-replicas=0 (nginx proxy may timeout on cold start)"
    PROXY_ISSUES+=("minReplicas")
  else
    echo "  [OK]    api-service: min-replicas=$API_MIN_REPLICAS"
  fi

  # Check frontend has API_FQDN env var
  API_FQDN_SET=$(az containerapp show \
    --name frontend-service \
    --resource-group "$RESOURCE_GROUP" \
    --query "properties.template.containers[0].env[?name=='API_FQDN'].value | [0]" -o tsv 2>/dev/null | tr -d '\r')

  if [[ -z "$API_FQDN_SET" ]]; then
    echo "  [WARN]  frontend-service: API_FQDN env var not set (nginx won't know the API FQDN)"
    PROXY_ISSUES+=("API_FQDN")
  else
    echo "  [OK]    frontend-service: API_FQDN=$API_FQDN_SET"
  fi

  # Check api-service FQDN matches frontend API_FQDN
  if [[ -n "$API_FQDN_SET" ]]; then
    API_ACTUAL_FQDN=$(az containerapp show \
      --name api-service \
      --resource-group "$RESOURCE_GROUP" \
      --query "properties.configuration.ingress.fqdn" -o tsv 2>/dev/null | tr -d '\r')

    if [[ "$API_FQDN_SET" != "$API_ACTUAL_FQDN" ]]; then
      echo "  [WARN]  FQDN mismatch: frontend has '$API_FQDN_SET' but api-service is '$API_ACTUAL_FQDN'"
      PROXY_ISSUES+=("fqdnMismatch")
    else
      echo "  [OK]    FQDN match confirmed"
    fi
  fi

else
  if [[ "$FRONTEND_EXISTS" -eq 0 ]]; then
    echo "  [SKIP]  No frontend-service found"
  fi
  if [[ "$API_EXISTS" -eq 0 ]]; then
    echo "  [SKIP]  No api-service found"
  fi
fi

echo ""

# ──────────────────────────────────────────────
# STEP 2c — Auto-fix proxy issues
# ──────────────────────────────────────────────
if [[ ${#PROXY_ISSUES[@]} -gt 0 ]]; then
  echo "Found ${#PROXY_ISSUES[@]} proxy configuration issue(s)."
  read -p "Auto-fix proxy issues? (y/N) " FIX_PROXY
  if [[ "$FIX_PROXY" == "y" || "$FIX_PROXY" == "Y" ]]; then

    for ISSUE in "${PROXY_ISSUES[@]}"; do
      case "$ISSUE" in
        allowInsecure)
          echo "  Fixing: enabling allowInsecure on api-service..."
          az containerapp ingress update \
            --name api-service \
            --resource-group "$RESOURCE_GROUP" \
            --allow-insecure >/dev/null
          echo "  [FIXED] allowInsecure=true"
          ;;
        minReplicas)
          echo "  Fixing: setting api-service min-replicas=1..."
          az containerapp update \
            --name api-service \
            --resource-group "$RESOURCE_GROUP" \
            --min-replicas 1 >/dev/null
          echo "  [FIXED] min-replicas=1"
          ;;
        API_FQDN|fqdnMismatch)
          API_FQDN=$(az containerapp show \
            --name api-service \
            --resource-group "$RESOURCE_GROUP" \
            --query "properties.configuration.ingress.fqdn" -o tsv 2>/dev/null | tr -d '\r')
          echo "  Fixing: setting API_FQDN=$API_FQDN on frontend-service..."
          az containerapp update \
            --name frontend-service \
            --resource-group "$RESOURCE_GROUP" \
            --set-env-vars "API_FQDN=$API_FQDN" >/dev/null
          echo "  [FIXED] API_FQDN=$API_FQDN"
          ;;
      esac
    done
    echo ""
  fi
fi

if [[ ${#FAILED_APPS[@]} -eq 0 ]]; then
  echo "Done."
  exit 0
fi

# ──────────────────────────────────────────────
# STEP 3 — Get system logs for failed apps
# ──────────────────────────────────────────────
echo "STEP 3 — Fetching system logs for failed apps..."
echo ""

IMAGE_PULL_FAILURES=()

for APP in "${FAILED_APPS[@]}"; do
  echo "  --- $APP ---"

  LOGS=$(az containerapp logs show \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --type system 2>/dev/null || echo "")

  if [[ -z "$LOGS" ]]; then
    echo "  No system logs available."
    echo ""
    continue
  fi

  # Check for ImagePullFailure
  if echo "$LOGS" | grep -qi "ImagePullFailure\|ImagePullBackOff\|toomanyrequests\|503 Service Unavailable"; then
    echo "  DIAGNOSIS: Image pull failure (Docker Hub rate limit or unavailable)"

    # Extract the failed image name
    FAILED_IMAGE=$(az containerapp show \
      --name "$APP" \
      --resource-group "$RESOURCE_GROUP" \
      --query "properties.template.containers[0].image" -o tsv 2>/dev/null | tr -d '\r')

    echo "  FAILED IMAGE: $FAILED_IMAGE"
    IMAGE_PULL_FAILURES+=("$APP|$FAILED_IMAGE")

  elif echo "$LOGS" | grep -qi "CrashLoopBackOff\|OOMKilled"; then
    echo "  DIAGNOSIS: Container crash loop — check console logs:"
    echo "    az containerapp logs show --name $APP --resource-group $RESOURCE_GROUP --type console"

  elif echo "$LOGS" | grep -qi "ContainerTerminated"; then
    echo "  DIAGNOSIS: Container terminated — check console logs for exit reason:"
    echo "    az containerapp logs show --name $APP --resource-group $RESOURCE_GROUP --type console"

  else
    echo "  DIAGNOSIS: Unknown issue. Raw system logs:"
    echo "$LOGS" | head -20
  fi
  echo ""
done

# ──────────────────────────────────────────────
# STEP 4 — Fix: Import failed images to ACR
# ──────────────────────────────────────────────
if [[ ${#IMAGE_PULL_FAILURES[@]} -eq 0 ]]; then
  echo "No image pull failures detected. Check console logs for other issues."
  exit 0
fi

echo "============================================"
echo " FIX: Import images to ACR"
echo "============================================"
echo ""
echo "Docker Hub is rate-limiting or unavailable."
echo "Fix: Import the public images into your own ACR, then update the container apps."
echo ""

# Find ACR in the resource group
ACR_NAME=$(az acr list --resource-group "$RESOURCE_GROUP" --query "[0].name" -o tsv 2>/dev/null | tr -d '\r')

if [[ -z "$ACR_NAME" ]]; then
  echo "ERROR: No ACR found in resource group '$RESOURCE_GROUP'."
  echo "Create one first, or import images manually."
  exit 1
fi

ACR_SERVER=$(az acr show --name "$ACR_NAME" --query loginServer -o tsv | tr -d '\r')
echo "Using ACR: $ACR_NAME ($ACR_SERVER)"
echo ""

read -p "Proceed with fix? (y/N) " CONFIRM
if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
  echo "Aborted. You can run the commands manually:"
  echo ""
  for ENTRY in "${IMAGE_PULL_FAILURES[@]}"; do
    APP="${ENTRY%%|*}"
    IMAGE="${ENTRY##*|}"
    # Normalize image for ACR import (add docker.io prefix if needed)
    if [[ "$IMAGE" != *"/"* ]]; then
      SOURCE="docker.io/library/$IMAGE"
    elif [[ "$IMAGE" != *"."* ]]; then
      SOURCE="docker.io/$IMAGE"
    else
      SOURCE="$IMAGE"
    fi
    LOCAL_TAG="${IMAGE##*/}"
    echo "  az acr import --name $ACR_NAME --source $SOURCE --image $LOCAL_TAG --force"
    echo "  az containerapp update --name $APP -g $RESOURCE_GROUP --image $ACR_SERVER/$LOCAL_TAG"
    echo ""
  done
  exit 0
fi

echo ""
for ENTRY in "${IMAGE_PULL_FAILURES[@]}"; do
  APP="${ENTRY%%|*}"
  IMAGE="${ENTRY##*|}"

  # Normalize image for ACR import
  if [[ "$IMAGE" != *"/"* ]]; then
    # Simple image like "adminer:latest" → docker.io/library/adminer:latest
    SOURCE="docker.io/library/$IMAGE"
  elif [[ "$IMAGE" != *"."* ]]; then
    # Namespaced image like "dpage/pgadmin4:latest" → docker.io/dpage/pgadmin4:latest
    SOURCE="docker.io/$IMAGE"
  else
    # Already fully qualified (e.g., myacr.azurecr.io/image:tag) — skip
    echo "  [SKIP] $APP uses ACR image: $IMAGE — not a Docker Hub issue"
    continue
  fi

  # Local tag is just the image:tag part
  LOCAL_TAG="${IMAGE##*/}"

  echo "  [$APP] Importing $SOURCE → $ACR_SERVER/$LOCAL_TAG"
  az acr import --name "$ACR_NAME" --source "$SOURCE" --image "$LOCAL_TAG" --force

  echo "  [$APP] Updating container app to use ACR image"
  az containerapp update \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image "$ACR_SERVER/$LOCAL_TAG"

  echo "  [$APP] Fixed!"
  echo ""
done

# ──────────────────────────────────────────────
# STEP 5 — Verify fix
# ──────────────────────────────────────────────
echo "============================================"
echo " Verifying fix..."
echo "============================================"
echo ""

sleep 10

for ENTRY in "${IMAGE_PULL_FAILURES[@]}"; do
  APP="${ENTRY%%|*}"

  STATUS=$(az containerapp revision list \
    --name "$APP" \
    --resource-group "$RESOURCE_GROUP" \
    --query "[0].properties.runningState" -o tsv 2>/dev/null | tr -d '\r' || echo "Unknown")

  if [[ "$STATUS" == "Running" ]]; then
    echo "  [OK]   $APP — Running"
  else
    echo "  [WAIT] $APP — Status: $STATUS (may take a minute to start)"
  fi
done

echo ""
echo "Done. If apps still show [WAIT], check again in ~30 seconds:"
echo "  az containerapp revision list --name <app-name> -g $RESOURCE_GROUP -o table"
