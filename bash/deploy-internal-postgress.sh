#!/usr/bin/env bash
set -evx

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/.."

############################################################
# Azure Container Apps Demo Deployment Script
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
#    |    postgres-service (internal TCP :5432)
#    |
#    +--> pgadmin-service (external HTTP)
#    |
#    +--> adminer-service (external HTTP)
#             |
#             v
#       postgres-service (internal TCP)
#
# Steps:
# 1 Create resource group
# 2 Create Azure Container Registry
# 3 Build container images (API + Frontend)
# 4 Create ACA environment
# 5 Deploy PostgreSQL internal service
# 6 Deploy Python API internal service
# 7 Deploy React Frontend external service
# 8 Deploy pgAdmin external service
# 9 Deploy Adminer external service
# 10 Test API connectivity
############################################################

############################
# Variables
############################

RESOURCE_GROUP="rg-aca-demo-internal"
LOCATION="northeurope"
ACA_ENV="aca-demo-internal"

# must be globally unique
ACR_NAME="academointernal$RANDOM"
echo "ACR_NAME: $ACR_NAME"

IMAGE_NAME="python-api"
IMAGE_TAG="v1"

# service names for service discovery
POSTGRES_APP="postgres-service"
API_APP="api-service"
PGADMIN_APP="pgadmin-service"
ADMINER_APP="adminer-service"
FRONTEND_APP="${FRONTEND_APP:-frontend-service}"
FRONTEND_IMAGE="${FRONTEND_IMAGE:-frontend}"

# pgAdmin login
PGADMIN_EMAIL="admin@example.com"
PGADMIN_PASSWORD="Admin123!"

echo "Using ACR: $ACR_NAME"

############################
# 1 Create resource group
############################

echo "STEP 1 - Creating resource group"

if az group show --name "$RESOURCE_GROUP" &>/dev/null; then
  echo "Resource group '$RESOURCE_GROUP' already exists — skipping."
else
  az group create \
    --name $RESOURCE_GROUP \
    --location $LOCATION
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
    --resource-group $RESOURCE_GROUP \
    --name $ACR_NAME \
    --sku Basic \
    --admin-enabled true \
    --tags project=practical-azure
fi

############################
# 3 Build container images (API + Frontend)
############################

echo "STEP 3 - Building container images in ACR"

echo "Building Python API image in ACR..."
az acr build \
  --registry $ACR_NAME \
  --image $IMAGE_NAME:$IMAGE_TAG \
  "$APP_DIR/services/backend/"

echo "Building Frontend image in ACR..."
az acr build \
  --registry "$ACR_NAME" \
  --image "$FRONTEND_IMAGE:$IMAGE_TAG" \
  "$APP_DIR/services/frontend/"

ACR_LOGIN_SERVER=$(az acr show \
  --name $ACR_NAME \
  --query loginServer \
  -o tsv)

echo "ACR LOGIN SERVER: $ACR_LOGIN_SERVER"

############################
# 4 Create ACA environment
############################

echo "STEP 4 - ACA environment"

if az containerapp env show --name "$ACA_ENV" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "ACA environment '$ACA_ENV' already exists — skipping."
else
  az containerapp env create \
    --name $ACA_ENV \
    --resource-group $RESOURCE_GROUP \
    --location $LOCATION
fi

############################
# 5 Deploy PostgreSQL internal service
############################

echo "STEP 5 - Deploying PostgreSQL (internal TCP)"

if az containerapp show --name "$POSTGRES_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$POSTGRES_APP' already exists — updating..."
  az containerapp update \
    --name $POSTGRES_APP \
    --resource-group $RESOURCE_GROUP \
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
    --name $POSTGRES_APP \
    --resource-group $RESOURCE_GROUP \
    --environment $ACA_ENV \
    --image postgres:15 \
    --target-port 5432 \
    --ingress internal \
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
# 6 Deploy Python API internal service
############################

echo "STEP 6 - Deploying Python API (internal HTTP)"

if az containerapp show --name "$API_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$API_APP' already exists — updating..."
  az containerapp update \
    --name $API_APP \
    --resource-group $RESOURCE_GROUP \
    --image $ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG \
    --set-env-vars \
        DB_HOST=$POSTGRES_APP \
        DB_NAME=demo \
        DB_USER=postgres \
        DB_PASSWORD=postgres \
        DB_PORT=5432 \
    --min-replicas 1 \
    --max-replicas 5
else
  az containerapp create \
    --name $API_APP \
    --resource-group $RESOURCE_GROUP \
    --environment $ACA_ENV \
    --image $ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG \
    --target-port 5000 \
    --ingress internal \
    --registry-server $ACR_LOGIN_SERVER \
    --env-vars \
        DB_HOST=$POSTGRES_APP \
        DB_NAME=demo \
        DB_USER=postgres \
        DB_PASSWORD=postgres \
        DB_PORT=5432 \
    --min-replicas 1 \
    --max-replicas 5
fi

# Enable HTTP access for nginx reverse proxy
az containerapp ingress update \
  --name $API_APP \
  --resource-group $RESOURCE_GROUP \
  --allow-insecure

############################
# 7 Deploy React Frontend external service
############################

echo "STEP 7 - Deploying React Frontend (external HTTP)"

# Get API internal FQDN for nginx reverse proxy
API_FQDN=$(az containerapp show \
  --name $API_APP \
  --resource-group $RESOURCE_GROUP \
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
# 8 Deploy pgAdmin external service
############################

echo "STEP 8 - Deploying pgAdmin (external HTTP)"

if az containerapp show --name "$PGADMIN_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$PGADMIN_APP' already exists — updating..."
  az containerapp update \
    --name $PGADMIN_APP \
    --resource-group $RESOURCE_GROUP \
    --image docker.io/dpage/pgadmin4:latest \
    --set-env-vars \
        PGADMIN_DEFAULT_EMAIL=$PGADMIN_EMAIL \
        PGADMIN_DEFAULT_PASSWORD=$PGADMIN_PASSWORD \
        PGADMIN_CONFIG_ENHANCED_COOKIE_PROTECTION=False \
        PGADMIN_CONFIG_LOGIN_BANNER="'ACA Demo pgAdmin'" \
        PGADMIN_LISTEN_PORT=5050 \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
else
  az containerapp create \
    --name $PGADMIN_APP \
    --resource-group $RESOURCE_GROUP \
    --environment $ACA_ENV \
    --image docker.io/dpage/pgadmin4:latest \
    --target-port 5050 \
    --ingress external \
    --env-vars \
        PGADMIN_DEFAULT_EMAIL=$PGADMIN_EMAIL \
        PGADMIN_DEFAULT_PASSWORD=$PGADMIN_PASSWORD \
        PGADMIN_CONFIG_ENHANCED_COOKIE_PROTECTION=False \
        PGADMIN_CONFIG_LOGIN_BANNER="'ACA Demo pgAdmin'" \
        PGADMIN_LISTEN_PORT=5050 \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
fi

############################
# 9 Deploy Adminer external service
############################

echo "STEP 9 - Deploying Adminer (external HTTP)"

if az containerapp show --name "$ADMINER_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$ADMINER_APP' already exists — updating..."
  az containerapp update \
    --name $ADMINER_APP \
    --resource-group $RESOURCE_GROUP \
    --image adminer:latest \
    --cpu 0.25 \
    --memory 0.5Gi \
    --min-replicas 0 \
    --max-replicas 1
else
  az containerapp create \
    --name $ADMINER_APP \
    --resource-group $RESOURCE_GROUP \
    --environment $ACA_ENV \
    --image adminer:latest \
    --target-port 8080 \
    --ingress external \
    --cpu 0.25 \
    --memory 0.5Gi \
    --min-replicas 0 \
    --max-replicas 1
fi

############################
# 10 Test API connectivity
############################

echo "STEP 10 - Testing API"

API_URL=$(az containerapp show \
  --name $API_APP \
  --resource-group $RESOURCE_GROUP \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

PGADMIN_URL=$(az containerapp show \
  --name $PGADMIN_APP \
  --resource-group $RESOURCE_GROUP \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

ADMINER_URL=$(az containerapp show \
  --name $ADMINER_APP \
  --resource-group $RESOURCE_GROUP \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

FRONTEND_URL=$(az containerapp show \
  --name "$FRONTEND_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

echo ""
echo "Frontend URL:"
echo "https://$FRONTEND_URL"
echo ""

echo "API URL (internal only):"
echo "https://$API_URL"
echo ""

echo "pgAdmin URL:"
echo "https://$PGADMIN_URL"
echo ""

echo "Adminer URL:"
echo "https://$ADMINER_URL"
echo ""

echo "pgAdmin login:"
echo "  Email:    $PGADMIN_EMAIL"
echo "  Password: $PGADMIN_PASSWORD"
echo ""

echo "Testing API endpoints..."

curl --ssl-no-revoke https://$API_URL/
echo

curl --ssl-no-revoke https://$API_URL/health
echo

curl --ssl-no-revoke https://$API_URL/init
echo

curl --ssl-no-revoke https://$API_URL/products
echo

############################
# Save state file
############################
mkdir -p "$SCRIPT_DIR/state"
STATE_FILE="$SCRIPT_DIR/state/deploy-internal-postgress.state"

cat > "$STATE_FILE" <<STATE
# deploy-internal-postgress.sh — deployment state
# Generated: $(date -u '+%Y-%m-%dT%H:%M:%SZ')

RESOURCE_GROUP=$RESOURCE_GROUP
LOCATION=$LOCATION
ACA_ENV=$ACA_ENV
ACR_NAME=$ACR_NAME
ACR_LOGIN_SERVER=$ACR_LOGIN_SERVER

# --- Frontend Service ---
FRONTEND_URL=https://$FRONTEND_URL

# --- API Service (internal) ---
API_URL=https://$API_URL

# --- pgAdmin ---
PGADMIN_URL=https://$PGADMIN_URL
PGADMIN_EMAIL=$PGADMIN_EMAIL
PGADMIN_PASSWORD=$PGADMIN_PASSWORD

# --- Adminer ---
ADMINER_URL=https://$ADMINER_URL

# --- PostgreSQL (internal only) ---
POSTGRES_HOST=$POSTGRES_APP
POSTGRES_PORT=5432
POSTGRES_DB=demo
POSTGRES_USER=postgres
POSTGRES_PASSWORD=postgres

# --- Cleanup ---
# az group delete --name $RESOURCE_GROUP --yes
STATE

echo ""
echo "State saved to: $STATE_FILE"

echo ""
echo "Demo completed!"
echo ""

echo "Next manual step in pgAdmin:"
echo "1. Open https://$PGADMIN_URL"
echo "2. Login with the credentials above"
echo "3. Add a new server with:"
echo "   Host name/address: $POSTGRES_APP"
echo "   Port: 5432"
echo "   Maintenance DB: demo"
echo "   Username: postgres"
echo "   Password: postgres"
echo ""

echo "Next manual step in Adminer:"
echo "1. Open https://$ADMINER_URL"
echo "2. System: PostgreSQL"
echo "3. Server: $POSTGRES_APP"
echo "4. Username: postgres"
echo "5. Password: postgres"
echo "6. Database: demo"
echo ""

echo "Cleanup when finished:"
echo "az group delete --name $RESOURCE_GROUP --yes"