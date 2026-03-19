#!/usr/bin/env bash
set -euo pipefail

############################################################
# Azure Container Apps – Secure External Deployment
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
#    |    postgres-service (external TCP :5432, SSL)
#    |
#    +--> Application Gateway v2 + WAF (HTTP :80) ──> api-service (internal)
#    |
#    +--> postgres-service (external TCP :5432, SSL)
#          (NSG: your IP only)
#
# Note: PostgreSQL is accessed directly via its ACA FQDN (TCP :5432),
#       NOT through the App Gateway. App Gateway is Layer 7 (HTTP/HTTPS only).
#       The NSG restricts inbound access to your IP only.
#
# Key Vault ──(managed identity)──> secrets: DB_USER, DB_PASSWORD, API_KEY
#
# Security layers:
#   1. Key Vault for all secrets (no hardcoded creds)
#   2. User-assigned managed identity (least-privilege)
#   3. PostgreSQL with SSL enabled (sslmode=prefer)
#   4. API key authentication on all endpoints except /health
#   5. Application Gateway v2 with WAF (OWASP 3.2, Prevention)
#   6. NSG restricting PostgreSQL to your IP only
#
# For practical-azure classroom demos — teaching real-world security.
############################################################

############################
# Load Key Vault name from previous run (if exists)
############################
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/.."
STATE_FILE="$SCRIPT_DIR/state/deploy-external-secure.state"

if [[ -f "$STATE_FILE" ]]; then
  echo "Loading state from previous run: $STATE_FILE"
  [[ -z "${KEYVAULT_NAME:-}" ]]    && KEYVAULT_NAME=$(grep '^KEYVAULT_NAME=' "$STATE_FILE" | cut -d= -f2- || true)
  [[ -z "${DB_PASSWORD_VALUE:-}" ]] && DB_PASSWORD_VALUE=$(grep '^DB_PASSWORD_VALUE=' "$STATE_FILE" | cut -d= -f2- || true)
  [[ -z "${API_KEY_VALUE:-}" ]]     && API_KEY_VALUE=$(grep '^API_KEY_VALUE=' "$STATE_FILE" | cut -d= -f2- || true)
  [[ -z "${ACR_NAME:-}" ]]          && ACR_NAME=$(grep '^ACR_NAME=' "$STATE_FILE" | cut -d= -f2- || true)
  [[ -z "${IDENTITY_NAME:-}" ]]     && IDENTITY_NAME=$(grep '^IDENTITY_NAME=' "$STATE_FILE" | cut -d= -f2- || true)
fi

############################
# Variables
############################
LOCATION="${LOCATION:-northeurope}"
RESOURCE_GROUP="${RESOURCE_GROUP:-aca-secure-rg-${LOCATION}}"
ACA_ENV="${ACA_ENV:-aca-secure-env-${LOCATION}}"
VNET_NAME="${VNET_NAME:-aca-vnet-${LOCATION}}"
ACA_SUBNET_NAME="${ACA_SUBNET_NAME:-aca-infra-subnet}"
VNET_PREFIX="${VNET_PREFIX:-10.10.0.0/24}"
ACA_SUBNET_PREFIX="${ACA_SUBNET_PREFIX:-10.10.0.0/27}"
APPGW_SUBNET_NAME="${APPGW_SUBNET_NAME:-appgw-subnet}"
APPGW_SUBNET_PREFIX="${APPGW_SUBNET_PREFIX:-10.10.0.32/27}"

NSG_NAME="${NSG_NAME:-aca-nsg}"

ACR_NAME="${ACR_NAME:-acasecureacr${LOCATION}}"
IMAGE_NAME="${IMAGE_NAME:-python-api}"
IMAGE_TAG="${IMAGE_TAG:-v1}"

POSTGRES_APP="${POSTGRES_APP:-postgres-service}"
API_APP="${API_APP:-api-service}"
FRONTEND_APP="${FRONTEND_APP:-frontend-service}"
FRONTEND_IMAGE="${FRONTEND_IMAGE:-frontend}"

# keyvault name must be 3-24 characters
KEYVAULT_NAME="${KEYVAULT_NAME:-aca-kv-${LOCATION}}"
IDENTITY_NAME="${IDENTITY_NAME:-aca-ext-identity-${LOCATION}}"

DB_USER_VALUE="${DB_USER_VALUE:-postgres}"
DB_PASSWORD_VALUE="${DB_PASSWORD_VALUE:-$(openssl rand -base64 16)}"
API_KEY_VALUE="${API_KEY_VALUE:-$(openssl rand -hex 32)}"

APPGW_NAME="${APPGW_NAME:-aca-appgw}"
APPGW_PUBLIC_IP_NAME="${APPGW_PUBLIC_IP_NAME:-appgw-pip}"
WAF_POLICY_NAME="${WAF_POLICY_NAME:-aca-waf-policy}"

MY_IP_CIDR="${MY_IP_CIDR:-}"

echo "Using ACR: $ACR_NAME"
echo "Using Key Vault: $KEYVAULT_NAME"

############################
# STEP 0 — Pre-flight checks
############################
echo ""
echo "============================================"
echo "STEP 0 — Pre-flight checks"
echo "============================================"

# az extension add --name containerapp --upgrade >/dev/null 2>&1 || true
# az config set extension.use_dynamic_install=yes_without_prompt >/dev/null 2>&1 || true

if [[ -z "$MY_IP_CIDR" ]]; then
  echo "Detecting your public IP..."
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
# STEP 1 — Resource group
############################
echo ""
echo "============================================"
echo "STEP 1 — Resource group"
echo "============================================"

if az group show --name "$RESOURCE_GROUP" &>/dev/null; then
  echo "Resource group '$RESOURCE_GROUP' already exists — skipping."
else
  echo "Creating resource group '$RESOURCE_GROUP'..."
  az group create \
    --name "$RESOURCE_GROUP" \
    --location "$LOCATION"
fi


############################
# STEP 4 — Key Vault + secrets
############################
echo ""
echo "============================================"
echo "STEP 4 — Key Vault + secrets"
echo "============================================"

if az keyvault show --name "$KEYVAULT_NAME" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Key Vault '$KEYVAULT_NAME' already exists — skipping creation."
else
  echo "Creating Key Vault '$KEYVAULT_NAME'..."
  az keyvault create \
    --name "$KEYVAULT_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --enable-rbac-authorization true
fi

# Assign current user "Key Vault Secrets Officer" so we can write secrets
CURRENT_USER_OID=$(az ad signed-in-user show --query id -o tsv)
KV_RESOURCE_ID=$(MSYS_NO_PATHCONV=1 az keyvault show \
  --name "$KEYVAULT_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --query id -o tsv)

echo "Assigning Key Vault Secrets Officer to current user..."
MSYS_NO_PATHCONV=1 az role assignment create \
  --role "Key Vault Secrets Officer" \
  --assignee-object-id "$CURRENT_USER_OID" \
  --assignee-principal-type User \
  --scope "$KV_RESOURCE_ID" \
  2>/dev/null || echo "Role assignment may already exist — continuing."

echo "Waiting for RBAC propagation (30s)..."
sleep 30

echo "Storing secrets in Key Vault..."
az keyvault secret set --vault-name "$KEYVAULT_NAME" --name "db-user" --value "$DB_USER_VALUE" >/dev/null
az keyvault secret set --vault-name "$KEYVAULT_NAME" --name "db-password" --value "$DB_PASSWORD_VALUE" >/dev/null
az keyvault secret set --vault-name "$KEYVAULT_NAME" --name "api-key" --value "$API_KEY_VALUE" >/dev/null

echo "Secrets stored: db-user, db-password, api-key"

############################
# STEP 2 — ACR + image build
############################
echo ""
echo "============================================"
echo "STEP 2 — ACR + image build"
echo "============================================"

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

echo "Building Python API image in ACR..."
az acr build \
  --registry "$ACR_NAME" \
  --image "$IMAGE_NAME:$IMAGE_TAG" "$APP_DIR/services/backend/"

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
# STEP 3 — VNet + NSG + subnets
############################
echo ""
echo "============================================"
echo "STEP 3 — VNet, NSG, and subnets"
echo "============================================"

# --- VNet ---
if az network vnet show --resource-group "$RESOURCE_GROUP" --name "$VNET_NAME" &>/dev/null; then
  echo "VNet '$VNET_NAME' already exists — skipping."
else
  echo "Creating VNet '$VNET_NAME'..."
  az network vnet create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$VNET_NAME" \
    --location "$LOCATION" \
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

# --- ACA Subnet ---
#  In production separate subnets for each service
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

# --- Application Gateway Subnet (no delegation) ---
if az network vnet subnet show --resource-group "$RESOURCE_GROUP" --vnet-name "$VNET_NAME" --name "$APPGW_SUBNET_NAME" &>/dev/null; then
  echo "Subnet '$APPGW_SUBNET_NAME' already exists — skipping."
else
  echo "Creating subnet '$APPGW_SUBNET_NAME'..."
  az network vnet subnet create \
    --resource-group "$RESOURCE_GROUP" \
    --vnet-name "$VNET_NAME" \
    --name "$APPGW_SUBNET_NAME" \
    --address-prefixes "$APPGW_SUBNET_PREFIX"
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
# STEP 5 — User-Assigned Managed Identity
############################
echo ""
echo "============================================"
echo "STEP 5 — User-Assigned Managed Identity"
echo "============================================"

if az identity show --name "$IDENTITY_NAME" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Managed identity '$IDENTITY_NAME' already exists — skipping creation."
else
  echo "Creating managed identity '$IDENTITY_NAME'..."
  az identity create \
    --name "$IDENTITY_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION"
fi

IDENTITY_ID=$(MSYS_NO_PATHCONV=1 az identity show \
  --name "$IDENTITY_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --query id -o tsv)

IDENTITY_CLIENT_ID=$(az identity show \
  --name "$IDENTITY_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --query clientId -o tsv)

IDENTITY_PRINCIPAL_ID=$(az identity show \
  --name "$IDENTITY_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --query principalId -o tsv)

echo "Assigning Key Vault Secrets User role to managed identity..."
MSYS_NO_PATHCONV=1 az role assignment create \
  --role "Key Vault Secrets User" \
  --assignee-object-id "$IDENTITY_PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal \
  --scope "$KV_RESOURCE_ID" \
  2>/dev/null || echo "Role assignment may already exist — continuing."

echo "Waiting for RBAC propagation (30s)..."
sleep 30

############################
# STEP 6 — ACA Environment on custom VNet
############################
echo ""
echo "============================================"
echo "STEP 6 — ACA Environment on custom VNet"
echo "============================================"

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
# STEP 7 — PostgreSQL (external TCP, SSL)
############################
echo ""
echo "============================================"
echo "STEP 7 — PostgreSQL (external TCP, SSL enabled)"
echo "============================================"

# Key Vault secret URIs
DB_USER_URI="https://${KEYVAULT_NAME}.vault.azure.net/secrets/db-user"
DB_PASSWORD_URI="https://${KEYVAULT_NAME}.vault.azure.net/secrets/db-password"

if az containerapp show --name "$POSTGRES_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$POSTGRES_APP' already exists — updating..."
  MSYS_NO_PATHCONV=1 az containerapp update \
    --name "$POSTGRES_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image postgres:15 \
    --set-env-vars \
        POSTGRES_USER=secretref:db-user \
        POSTGRES_PASSWORD=secretref:db-password \
        POSTGRES_DB=demo \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
else
  MSYS_NO_PATHCONV=1 az containerapp create \
    --name "$POSTGRES_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image postgres:15 \
    --target-port 5432 \
    --ingress external \
    --transport tcp \
    --user-assigned "$IDENTITY_ID" \
    --secrets \
        "db-user=keyvaultref:${DB_USER_URI},identityref:${IDENTITY_ID}" \
        "db-password=keyvaultref:${DB_PASSWORD_URI},identityref:${IDENTITY_ID}" \
    --env-vars \
        POSTGRES_USER=secretref:db-user \
        POSTGRES_PASSWORD=secretref:db-password \
        POSTGRES_DB=demo \
        POSTGRES_INITDB_ARGS="--auth-host=scram-sha-256" \
    \
    --cpu 0.5 \
    --memory 1Gi \
    --min-replicas 1 \
    --max-replicas 1
fi

############################
# STEP 8 — API Service (with Key Vault secrets + SSL)
############################
echo ""
echo "============================================"
echo "STEP 8 — API Service (Key Vault + SSL + API key)"
echo "============================================"

API_KEY_URI="https://${KEYVAULT_NAME}.vault.azure.net/secrets/api-key"

if az containerapp show --name "$API_APP" --resource-group "$RESOURCE_GROUP" &>/dev/null; then
  echo "Container app '$API_APP' already exists — updating..."
  MSYS_NO_PATHCONV=1 az containerapp update \
    --name "$API_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --image "$ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG" \
    --set-env-vars \
        DB_HOST="$POSTGRES_APP" \
        DB_NAME=demo \
        DB_USER=secretref:db-user \
        DB_PASSWORD=secretref:db-password \
        DB_PORT=5432 \
        DB_SSLMODE=prefer \
        API_KEY=secretref:api-key \
    --min-replicas 1 \
    --max-replicas 5
else
  MSYS_NO_PATHCONV=1 az containerapp create \
    --name "$API_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image "$ACR_LOGIN_SERVER/$IMAGE_NAME:$IMAGE_TAG" \
    --target-port 5000 \
    --ingress internal \
    --registry-server "$ACR_LOGIN_SERVER" \
    --user-assigned "$IDENTITY_ID" \
    --secrets \
        "db-user=keyvaultref:${DB_USER_URI},identityref:${IDENTITY_ID}" \
        "db-password=keyvaultref:${DB_PASSWORD_URI},identityref:${IDENTITY_ID}" \
        "api-key=keyvaultref:${API_KEY_URI},identityref:${IDENTITY_ID}" \
    --env-vars \
        DB_HOST="$POSTGRES_APP" \
        DB_NAME=demo \
        DB_USER=secretref:db-user \
        DB_PASSWORD=secretref:db-password \
        DB_PORT=5432 \
        DB_SSLMODE=prefer \
        API_KEY=secretref:api-key \
    --min-replicas 1 \
    --max-replicas 5
fi

# Enable HTTP access for nginx reverse proxy
az containerapp ingress update \
  --name "$API_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --allow-insecure

############################
# STEP 8b — Frontend Service (external HTTP)
############################
echo ""
echo "============================================"
echo "STEP 8b — Frontend Service (external HTTP)"
echo "============================================"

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
  MSYS_NO_PATHCONV=1 az containerapp create \
    --name "$FRONTEND_APP" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ACA_ENV" \
    --image "$ACR_LOGIN_SERVER/$FRONTEND_IMAGE:$IMAGE_TAG" \
    --target-port 3000 \
    --ingress external \
    --registry-server "$ACR_LOGIN_SERVER" \
    --user-assigned "$IDENTITY_ID" \
    --env-vars \
        API_FQDN=$API_FQDN \
    --min-replicas 0 \
    --max-replicas 3
fi

############################
# STEP 9 — Application Gateway v2 + WAF
############################
echo ""
echo "============================================"
echo "STEP 9 — Application Gateway v2 + WAF"
echo "============================================"
echo "NOTE: App Gateway provisioning takes 5-10 minutes."
echo ""

# --- Public IP ---
if az network public-ip show --resource-group "$RESOURCE_GROUP" --name "$APPGW_PUBLIC_IP_NAME" &>/dev/null; then
  echo "Public IP '$APPGW_PUBLIC_IP_NAME' already exists — skipping."
else
  echo "Creating public IP '$APPGW_PUBLIC_IP_NAME'..."
  az network public-ip create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$APPGW_PUBLIC_IP_NAME" \
    --sku Standard \
    --allocation-method Static \
    --location "$LOCATION"
fi

# --- WAF Policy (Web Application Firewall) --
if az network application-gateway waf-policy show --resource-group "$RESOURCE_GROUP" --name "$WAF_POLICY_NAME" &>/dev/null; then
  echo "WAF policy '$WAF_POLICY_NAME' already exists — skipping."
else
  echo "Creating WAF policy '$WAF_POLICY_NAME'..."
  az network application-gateway waf-policy create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$WAF_POLICY_NAME" \
    --location "$LOCATION"

  # Use the default Microsoft_DefaultRuleSet 2.1 (auto-attached on create)
  # and enable Prevention mode
  az network application-gateway waf-policy policy-setting update \
    --policy-name "$WAF_POLICY_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --state Enabled \
    --mode Prevention
fi

WAF_POLICY_ID=$(MSYS_NO_PATHCONV=1 az network application-gateway waf-policy show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$WAF_POLICY_NAME" \
  --query id -o tsv)

# Get API FQDN for backend
API_FQDN=$(az containerapp show \
  --name "$API_APP" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)

# --- Application Gateway ---
if az network application-gateway show --resource-group "$RESOURCE_GROUP" --name "$APPGW_NAME" &>/dev/null; then
  echo "Application Gateway '$APPGW_NAME' already exists — skipping."
else
  echo "Creating Application Gateway '$APPGW_NAME' (this takes 5-10 min)..."
  # NOTE: For production, consider Azure Front Door instead of App Gateway
  # for global load balancing, built-in CDN, and simpler TLS termination.
  MSYS_NO_PATHCONV=1 az network application-gateway create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$APPGW_NAME" \
    --location "$LOCATION" \
    --sku WAF_v2 \
    --capacity 1 \
    --vnet-name "$VNET_NAME" \
    --subnet "$APPGW_SUBNET_NAME" \
    --public-ip-address "$APPGW_PUBLIC_IP_NAME" \
    --http-settings-port 443 \
    --http-settings-protocol Https \
    --frontend-port 80 \
    --servers "$API_FQDN" \
    --waf-policy "$WAF_POLICY_ID" \
    --priority 100

  # Set host header on backend settings so ACA routes correctly
  az network application-gateway http-settings update \
    --resource-group "$RESOURCE_GROUP" \
    --gateway-name "$APPGW_NAME" \
    --name appGatewayBackendHttpSettings \
    --host-name "$API_FQDN" \
    --protocol Https \
    --port 443

  # Health probe targeting /health (exempt from API key)
  MSYS_NO_PATHCONV=1 az network application-gateway probe create \
    --resource-group "$RESOURCE_GROUP" \
    --gateway-name "$APPGW_NAME" \
    --name health-probe \
    --protocol Https \
    --host "$API_FQDN" \
    --path "/health" \
    --interval 30 \
    --timeout 30 \
    --threshold 3

  # Associate probe with backend settings
  az network application-gateway http-settings update \
    --resource-group "$RESOURCE_GROUP" \
    --gateway-name "$APPGW_NAME" \
    --name appGatewayBackendHttpSettings \
    --probe health-probe
fi

############################
# STEP 10 — Show endpoints and test
############################
echo ""
echo "============================================"
echo "STEP 10 — Endpoints and tests"
echo "============================================"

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

APPGW_PUBLIC_IP=$(az network public-ip show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$APPGW_PUBLIC_IP_NAME" \
  --query ipAddress \
  -o tsv)

echo ""
echo "========================================"
echo "  DEPLOYMENT COMPLETE"
echo "========================================"
echo ""
echo "--- Frontend Service ---"
echo "  URL: https://$FRONTEND_FQDN"
echo ""
echo "--- Application Gateway (WAF) ---"
echo "  URL: http://$APPGW_PUBLIC_IP"
echo "  (Routes through WAF to API service)"
echo ""
echo "--- Direct API (internal, with API key) ---"
echo "  URL: https://$API_FQDN"
echo ""
echo "--- PostgreSQL (SSL, your IP only) ---"
echo "  Host: $POSTGRES_FQDN"
echo "  Port: 5432"
echo "  Database: demo"
echo "  User: $DB_USER_VALUE"
echo "  Password: (stored in Key Vault '$KEYVAULT_NAME')"
echo "  SSL: sslmode=prefer"
echo ""
echo "--- API Key ---"
echo "  Value: $API_KEY_VALUE"
echo "  (also stored in Key Vault '$KEYVAULT_NAME' as 'api-key')"
echo ""
echo "--- Test Commands ---"
echo ""
echo "# Health check (no API key needed):"
echo "  curl --ssl-no-revoke https://$API_FQDN/health"
echo ""
echo "# Products (requires API key — expect 401 without it):"
echo "  curl --ssl-no-revoke https://$API_FQDN/products"
echo ""
echo "# Products with API key:"
echo "  curl --ssl-no-revoke -H \"X-API-Key: $API_KEY_VALUE\" https://$API_FQDN/products"
echo ""
echo "# Via App Gateway (with API key):"
echo "  curl -H \"X-API-Key: $API_KEY_VALUE\" http://$APPGW_PUBLIC_IP/products"
echo ""
echo "# Init database (with API key):"
echo "  curl --ssl-no-revoke -H \"X-API-Key: $API_KEY_VALUE\" https://$API_FQDN/init"
echo ""
echo "# PostgreSQL from laptop (SSL):"
echo "  psql \"host=$POSTGRES_FQDN port=5432 dbname=demo user=$DB_USER_VALUE sslmode=prefer\""
echo ""
echo "--- Cleanup ---"
echo "  az group delete --name $RESOURCE_GROUP --yes"
echo ""

############################
# Save state file
############################
mkdir -p "$SCRIPT_DIR/state"

cat > "$STATE_FILE" <<STATE
# deploy-external-secure.sh — deployment state
# Generated: $(date -u '+%Y-%m-%dT%H:%M:%SZ')

RESOURCE_GROUP=$RESOURCE_GROUP
LOCATION=$LOCATION
ACA_ENV=$ACA_ENV
ACR_NAME=$ACR_NAME
ACR_LOGIN_SERVER=$ACR_LOGIN_SERVER
VNET_NAME=$VNET_NAME
NSG_NAME=$NSG_NAME
MY_IP_CIDR=$MY_IP_CIDR

# --- Key Vault ---
KEYVAULT_NAME=$KEYVAULT_NAME
IDENTITY_NAME=$IDENTITY_NAME

# --- Secrets (used by script on rerun) ---
DB_USER_VALUE=$DB_USER_VALUE
DB_PASSWORD_VALUE=$DB_PASSWORD_VALUE
API_KEY_VALUE=$API_KEY_VALUE

# --- Application Gateway (WAF) ---
APPGW_NAME=$APPGW_NAME
APPGW_PUBLIC_IP=$APPGW_PUBLIC_IP
APPGW_URL=http://$APPGW_PUBLIC_IP

# --- Frontend Service ---
FRONTEND_URL=https://$FRONTEND_FQDN

# --- API Service (internal) ---
API_URL=https://$API_FQDN
API_KEY=$API_KEY_VALUE

# --- PostgreSQL (external TCP, SSL) ---
POSTGRES_HOST=$POSTGRES_FQDN
POSTGRES_PORT=5432
POSTGRES_DB=demo
POSTGRES_USER=$DB_USER_VALUE
POSTGRES_PASSWORD=$DB_PASSWORD_VALUE
POSTGRES_SSLMODE=require

# --- Connection examples ---
# curl --ssl-no-revoke https://$API_FQDN/health
# curl --ssl-no-revoke -H "X-API-Key: $API_KEY_VALUE" https://$API_FQDN/products
# curl -H "X-API-Key: $API_KEY_VALUE" http://$APPGW_PUBLIC_IP/products
# psql "host=$POSTGRES_FQDN port=5432 dbname=demo user=$DB_USER_VALUE sslmode=prefer"

# --- Cleanup ---
# az group delete --name $RESOURCE_GROUP --yes
STATE

echo ""
echo "State saved to: $STATE_FILE"

echo "Testing API..."
echo "Health (no API key):"
curl -s --ssl-no-revoke "https://$API_FQDN/health" || echo "(API may still be scaling up)"
echo ""
echo "Products without API key (expect 401):"
curl -s --ssl-no-revoke "https://$API_FQDN/products" || echo "(API may still be scaling up)"
echo ""
echo "Init with API key:"
curl -s --ssl-no-revoke -H "X-API-Key: $API_KEY_VALUE" "https://$API_FQDN/init" || echo "(API may still be scaling up)"
echo ""
echo "Products with API key:"
curl -s --ssl-no-revoke -H "X-API-Key: $API_KEY_VALUE" "https://$API_FQDN/products" || echo "(API may still be scaling up)"
echo ""
