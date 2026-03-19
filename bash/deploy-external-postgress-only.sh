#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/.."

############################################################
# Azure Container Apps Demo Deployment Script (V2)
#
# Architecture:
#
# Internet
#    |
#    +--> frontend-service (external HTTP :3000)
#    |         |
#    |         v
#    |    api-service (internal HTTP :5000)
#    |         |
#    |         v
#    |    postgres-service (external TCP :5432)
#    |
#    +--> postgres-service (external TCP :5432)
#          (NSG: your IP only)
#
# Notes:
# - External TCP ingress in ACA requires a custom VNet-backed environment.
# - The ACA subnet must be dedicated and delegated to:
#     Microsoft.App/environments
# - From inside ACA, the API uses:
#     DB_HOST=postgres-service
# - From your laptop, use the external PostgreSQL FQDN.
############################################################

############################
# Variables
############################
RESOURCE_GROUP="${RESOURCE_GROUP:-aca-external-rg}"
LOCATION="${LOCATION:-northeurope}"
ACA_ENV="${ACA_ENV:-aca-external-env}"

VNET_NAME="${VNET_NAME:-aca-vnet}"
ACA_SUBNET_NAME="${ACA_SUBNET_NAME:-aca-infra-subnet}"
VNET_PREFIX="${VNET_PREFIX:-10.10.0.0/24}"
ACA_SUBNET_PREFIX="${ACA_SUBNET_PREFIX:-10.10.0.0/27}"

NSG_NAME="${NSG_NAME:-aca-nsg}"

ACR_NAME="${ACR_NAME:-acaexternal$RANDOM}"
IMAGE_NAME="${IMAGE_NAME:-python-api}"
IMAGE_TAG="${IMAGE_TAG:-v1}"

POSTGRES_APP="${POSTGRES_APP:-postgres-service}"
API_APP="${API_APP:-api-service}"
FRONTEND_APP="${FRONTEND_APP:-frontend-service}"
FRONTEND_IMAGE="${FRONTEND_IMAGE:-frontend}"

# Detect your public IP automatically for the NSG rule.
# Override manually if needed, for example:
#   export MY_IP_CIDR="1.2.3.4/32"
MY_IP_CIDR="${MY_IP_CIDR:-}"

echo "Using ACR: $ACR_NAME"

############################
# Pre-flight checks
############################
echo "STEP 0 - Pre-flight checks"

az extension add --name containerapp --upgrade >/dev/null 2>&1 || true
az config set extension.use_dynamic_install=yes_without_prompt >/dev/null 2>&1 || true

if [[ -z "$MY_IP_CIDR" ]]; then
  echo "Detecting your public IP..."
  # Uses OpenDNS via nslookup. Works well on Windows Git Bash if nslookup exists.
  DETECTED_IP="$(nslookup myip.opendns.com resolver1.opendns.com 2>/dev/null | awk '/^Address: / {print $2}' | tail -n 1 || true)"
  if [[ -n "$DETECTED_IP" ]]; then
    MY_IP_CIDR="${DETECTED_IP}/32"
  else
    echo "Could not auto-detect your public IP."
    echo "Set it manually, for example:"
    echo '  export MY_IP_CIDR="x.x.x.x/32"'
    exit 1
  fi
fi

echo "Allowing PostgreSQL inbound only from: $MY_IP_CIDR"

############################
# 1 Create resource group
############################
echo "STEP 1 - Resource group"
if az group show --name "$RESOURCE_GROUP" &>/dev/null; then
  echo "Resource group '$RESOURCE_GROUP' already exists — skipping."
else
  echo "Creating resource group '$RESOURCE_GROUP'..."
  az group create \
    --name "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --tags project=practical-azure
fi

############################
# 2 Create Azure Container Registry
############################
echo "STEP 2 - Azure Container Registry"

# Reuse existing ACR in this resource group if one exists
EXISTING_ACR=$(az acr list --resource-group "$RESOURCE_GROUP" --query "[0].name" -o tsv 2>/dev/null)
if [[ -n "$EXISTING_ACR" ]]; then
  echo "ACR '$EXISTING_ACR' already exists — reusing."
  ACR_NAME="$EXISTING_ACR"
else
  echo "Creating ACR '$ACR_NAME'..."
  az acr create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$ACR_NAME" \
    --sku Basic \
    --admin-enabled true \
    --tags project=practical-azure
fi

############################
# 3 Build Python image
############################
echo "STEP 3 - Building container images in ACR"

echo "Building Python API image in ACR..."
az acr build \
  --registry "$ACR_NAME" \
  --image "$IMAGE_NAME:$IMAGE_TAG" \
  "$APP_DIR/services/backend/"

echo "Building Frontend image in ACR..."
az acr build \
  --registry "$ACR_NAME" \
  --image "$FRONTEND_IMAGE:$IMAGE_TAG" \
  "$APP_DIR/services/frontend/"

ACR_LOGIN_SERVER=$(az acr show \
  --name "$ACR_NAME" \
  --query loginServer \
  -o tsv)

echo "ACR LOGIN SERVER: $ACR_LOGIN_SERVER"

############################
# 4 Create VNet + NSG + delegated subnet
############################
echo "STEP 4 - VNet, NSG, and subnet"

# --- VNet ---
if az network vnet show --resource-group "$RESOURCE_GROUP" --name "$VNET_NAME" &>/dev/null; then
  echo "VNet '$VNET_NAME' already exists — skipping."
else
  echo "Creating VNet '$VNET_NAME'..."
  az network vnet create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$VNET_NAME" \
    --address-prefixes "$VNET_PREFIX"
fi

# --- NSG ---
if az network nsg show --resource-group "$RESOURCE_GROUP" --name "$NSG_NAME" &>/dev/null; then
  echo "NSG '$NSG_NAME' already exists — skipping creation."
else
  echo "Creating NSG '$NSG_NAME'..."
  az network nsg create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$NSG_NAME" \
    --location "$LOCATION"
fi

# --- NSG rule: AllowPostgres5432Inbound ---
NSG_RULE_NAME="AllowPostgres5432Inbound"
EXISTING_SOURCES=""
if az network nsg rule show --resource-group "$RESOURCE_GROUP" --nsg-name "$NSG_NAME" --name "$NSG_RULE_NAME" &>/dev/null; then
  # Rule exists — check if our IP is already permitted
  EXISTING_SOURCES=$(az network nsg rule show \
    --resource-group "$RESOURCE_GROUP" \
    --nsg-name "$NSG_NAME" \
    --name "$NSG_RULE_NAME" \
    --query 'sourceAddressPrefixes || sourceAddressPrefix' \
    -o tsv)

  if echo "$EXISTING_SOURCES" | grep -qF "$MY_IP_CIDR"; then
    echo "NSG rule '$NSG_RULE_NAME' already permits $MY_IP_CIDR — skipping."
  else
    echo "NSG rule '$NSG_RULE_NAME' exists but does not include $MY_IP_CIDR — adding it."
    # Build updated list: existing sources + new IP
    UPDATED_SOURCES="$EXISTING_SOURCES $MY_IP_CIDR"
    az network nsg rule update \
      --resource-group "$RESOURCE_GROUP" \
      --nsg-name "$NSG_NAME" \
      --name "$NSG_RULE_NAME" \
      --source-address-prefixes $UPDATED_SOURCES
  fi
else
  echo "Creating NSG rule '$NSG_RULE_NAME' for $MY_IP_CIDR..."
  az network nsg rule create \
    --resource-group "$RESOURCE_GROUP" \
    --nsg-name "$NSG_NAME" \
    --name "$NSG_RULE_NAME" \
    --priority 200 \
    --access Allow \
    --direction Inbound \
    --protocol Tcp \
    --source-address-prefixes "$MY_IP_CIDR" \
    --source-port-ranges '*' \
    --destination-address-prefixes '*' \
    --destination-port-ranges 5432
fi

# --- Subnet ---
if az network vnet subnet show --resource-group "$RESOURCE_GROUP" --vnet-name "$VNET_NAME" --name "$ACA_SUBNET_NAME" &>/dev/null; then
  echo "Subnet '$ACA_SUBNET_NAME' already exists — skipping."
else
  echo "Creating subnet '$ACA_SUBNET_NAME'..."
  az network vnet subnet create \
    --resource-group "$RESOURCE_GROUP" \
    --vnet-name "$VNET_NAME" \
    --name "$ACA_SUBNET_NAME" \
    --address-prefixes "$ACA_SUBNET_PREFIX" \
    --delegations Microsoft.App/environments \
    --network-security-group "$NSG_NAME"
fi

# MSYS_NO_PATHCONV prevents Git Bash from mangling /subscriptions/... into C:/Program Files/Git/...
ACA_SUBNET_ID=$(MSYS_NO_PATHCONV=1 az network vnet subnet show \
  --resource-group "$RESOURCE_GROUP" \
  --vnet-name "$VNET_NAME" \
  --name "$ACA_SUBNET_NAME" \
  --query id \
  -o tsv)

echo "ACA_SUBNET_ID: $ACA_SUBNET_ID"

############################
# 5 Create ACA environment on custom VNet
############################
echo "STEP 5 - ACA environment on custom VNet"

if az containerapp env show --name "$ACA_ENV" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "ACA environment '$ACA_ENV' already exists — skipping."
else
  MSYS_NO_PATHCONV=1 az containerapp env create \
    --name "$ACA_ENV" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --infrastructure-subnet-resource-id "$ACA_SUBNET_ID"
fi

############################
# 6 Deploy PostgreSQL external TCP
############################
echo "STEP 6 - Deploying PostgreSQL (external TCP)"

if az containerapp show --name "$POSTGRES_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$POSTGRES_APP' already exists — updating..."
  az containerapp update \
    --name "$POSTGRES_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image postgres:15 \
    --set-env-vars \
        POSTGRES_USER=postgres \
        POSTGRES_PASSWORD=postgres \
        POSTGRES_DB=demo \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
else
  az containerapp create \
    --name "$POSTGRES_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image postgres:15 \
    --target-port 5432 \
    --ingress external \
    --transport tcp \
    --env-vars \
        POSTGRES_USER=postgres \
        POSTGRES_PASSWORD=postgres \
        POSTGRES_DB=demo \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
fi

############################
# 7 Deploy Python API internal HTTP
############################
echo "STEP 7 - Deploying Python API (internal HTTP)"

if az containerapp show --name "$API_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$API_APP' already exists — updating..."
  az containerapp update \
    --name "$API_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image "$ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG" \
    --set-env-vars \
        DB_HOST="$POSTGRES_APP" \
        DB_NAME=demo \
        DB_USER=postgres \
        DB_PASSWORD=postgres \
        DB_PORT=5432 \
    --min-replicas 1 \
    --max-replicas 5
else
  az containerapp create \
    --name "$API_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image "$ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG" \
    --target-port 5000 \
    --ingress internal \
    --registry-server "$ACR_LOGIN_SERVER" \
    --env-vars \
        DB_HOST="$POSTGRES_APP" \
        DB_NAME=demo \
        DB_USER=postgres \
        DB_PASSWORD=postgres \
        DB_PORT=5432 \
    --min-replicas 1 \
    --max-replicas 5
fi

# Enable HTTP access for nginx reverse proxy
az containerapp ingress update \
  --name "$API_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --allow-insecure

############################
# 8 Deploy React Frontend external HTTP
############################
echo "STEP 8 - Deploying React Frontend (external HTTP)"

# Get API internal FQDN for nginx reverse proxy
API_FQDN=$(az containerapp show \
  --name "$API_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)
echo "API internal FQDN: $API_FQDN"

if az containerapp show --name "$FRONTEND_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$FRONTEND_APP' already exists — updating..."
  az containerapp update \
    --name "$FRONTEND_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image "$ACR_LOGIN_SERVER/$FRONTEND_IMAGE:$IMAGE_TAG" \
    --set-env-vars \
        API_FQDN=$API_FQDN \
    --min-replicas 0 \
    --max-replicas 3
else
  az containerapp create \
    --name "$FRONTEND_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image "$ACR_LOGIN_SERVER/$FRONTEND_IMAGE:$IMAGE_TAG" \
    --target-port 3000 \
    --ingress external \
    --registry-server "$ACR_LOGIN_SERVER" \
    --env-vars \
        API_FQDN=$API_FQDN \
    --min-replicas 0 \
    --max-replicas 3
fi

############################
# 9 Show endpoints and test
############################
echo "STEP 9 - Fetching endpoints"

# FQDN Fully Qualified Domain Name
POSTGRES_FQDN=$(az containerapp show \
  --name "$POSTGRES_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

API_FQDN=$(az containerapp show \
  --name "$API_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

FRONTEND_FQDN=$(az containerapp show \
  --name "$FRONTEND_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

echo ""
echo "Frontend URL: https://$FRONTEND_FQDN"
echo ""
echo "API URL (internal): https://$API_FQDN"
echo ""
echo "External PostgreSQL endpoint for laptop tools:"
echo "  Host: $POSTGRES_FQDN"
echo "  Port: 5432"
echo "  Database: demo"
echo "  Username: postgres"
echo "  Password: postgres"
echo ""

############################
# Save state file
############################
mkdir -p "$SCRIPT_DIR/state"
STATE_FILE="$SCRIPT_DIR/state/deploy-external-postgress-only.state"

cat > "$STATE_FILE" <<STATE
# deploy-external-postgress-only.sh — deployment state
# Generated: $(date -u '+%Y-%m-%dT%H:%M:%SZ')

RESOURCE_GROUP=$RESOURCE_GROUP
LOCATION=$LOCATION
ACA_ENV=$ACA_ENV
ACR_NAME=$ACR_NAME
ACR_LOGIN_SERVER=$ACR_LOGIN_SERVER
VNET_NAME=$VNET_NAME
NSG_NAME=$NSG_NAME
MY_IP_CIDR=$MY_IP_CIDR

# --- Frontend Service ---
FRONTEND_URL=https://$FRONTEND_FQDN

# --- API Service (internal) ---
API_URL=https://$API_FQDN

# --- PostgreSQL (external TCP) ---
POSTGRES_HOST=$POSTGRES_FQDN
POSTGRES_PORT=5432
POSTGRES_DB=demo
POSTGRES_USER=postgres
POSTGRES_PASSWORD=postgres

# --- Connection examples ---
# curl --ssl-no-revoke https://$API_FQDN/products
# psql -h $POSTGRES_FQDN -p 5432 -U postgres -d demo

# --- Cleanup ---
# az group delete --name $RESOURCE_GROUP --yes
STATE

echo ""
echo "State saved to: $STATE_FILE"

echo "Testing API..."
echo "running health: https://$API_FQDN/health"
curl --ssl-no-revoke "https://$API_FQDN/health"

echo "running init: https://$API_FQDN/init"
curl --ssl-no-revoke "https://$API_FQDN/init"

echo "running products: https://$API_FQDN/products"
curl --ssl-no-revoke "https://$API_FQDN/products"
echo

echo ""
echo "Laptop connection examples:"
echo "  psql -h $POSTGRES_FQDN -p 5432 -U postgres -d demo"
echo ""
echo "Cleanup:"
echo "  az group delete --name $RESOURCE_GROUP --yes"
